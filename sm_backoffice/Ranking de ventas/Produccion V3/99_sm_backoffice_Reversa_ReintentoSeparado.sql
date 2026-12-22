-- ════════════════════════════════════════════════════════════════════════════════════
-- 99 · REVERSA DE PRODUCCION V3 (SOLO SI HACE FALTA) — Azure, servidor de sm_backoffice
-- Deja todo como estaba antes del 02 y el 03:
--   * borra el job "(reintentos)" y devuelve el reintento al job de importación;
--   * restaura la versión anterior de vta.rvd_ReintentarDiasPendientes (Produccion V2/06, sección 5).
-- CANDADO: no hace nada salvo que se cambie @confirmo_reversa = 1 abajo. Después, ejecutar completo.
-- ════════════════════════════════════════════════════════════════════════════════════
USE msdb;
GO

DECLARE @confirmo_reversa BIT = 0;   -- ← cambiar a 1 para ejecutar la reversa

IF @confirmo_reversa = 0
BEGIN
    RAISERROR(N'Reversa NO ejecutada: cambiar @confirmo_reversa = 1 para confirmar.', 16, 1);
    SET NOEXEC ON;
END
ELSE IF @@TRANCOUNT > 0
BEGIN
    RAISERROR(N'Hay una transacción abierta en esta ventana: cerrarla antes de seguir. No se ejecutó nada.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- ─── 1. msdb: borrar el job de reintentos y devolver el reintento al job de importación ─
IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'sm_backoffice - Ranking ventas (reintentos)')
    EXEC dbo.sp_delete_job @job_name = N'sm_backoffice - Ranking ventas (reintentos)', @delete_unused_schedule = 1;

DECLARE @paso INT = (SELECT s.step_id FROM dbo.sysjobsteps s
                     JOIN dbo.sysjobs j ON j.job_id = s.job_id
                     WHERE j.name = N'sm_backoffice - Ranking ventas (importacion)'
                       AND s.step_name = N'Importar venta');

EXEC dbo.sp_update_jobstep
    @job_name = N'sm_backoffice - Ranking ventas (importacion)',
    @step_id = @paso,
    @command = N'IF DATEPART(HOUR, GETDATE()) < 4
BEGIN
    DECLARE @ayer CHAR(8) = CONVERT(CHAR(8), DATEADD(DAY, -1, GETDATE()), 112);
    EXEC vta.rvd_ImportarVentaRanking @fecha = @ayer;
END;
EXEC vta.rvd_ImportarVentaRanking;
EXEC vta.rvd_ReintentarDiasPendientes;';

EXEC dbo.sp_update_job
    @job_name = N'sm_backoffice - Ranking ventas (importacion)',
    @description = N'Ranking de Ventas: trae la venta de GT/SV (KIO) y USA (RankingGNDSALE) y graba un bloque por tienda en vta.rvt_rvd_resumen_venta_diaria.';
GO

-- ─── 2. sm_backoffice: versión anterior del SP (idéntica a Produccion V2/06, sección 5) ─
USE sm_backoffice;
GO

CREATE OR ALTER PROCEDURE vta.rvd_ReintentarDiasPendientes
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @hoy DATE = CAST(GETDATE() AS DATE);
    DECLARE @dia DATE, @dia_txt CHAR(8), @tienda INT;

    DECLARE pendientes CURSOR LOCAL FAST_FORWARD FOR
        SELECT u.lik_fecha_negocio, u.lik_codigo_tie
        FROM (
            SELECT l.lik_fecha_negocio, l.lik_codigo_tie, l.lik_estado,
                   ROW_NUMBER() OVER (PARTITION BY l.lik_fecha_negocio, l.lik_codigo_tie
                                      ORDER BY l.lik_ejecucion DESC, l.lik_id DESC) AS orden
            FROM vta.rvt_lik_log_importacion_kio l
            WHERE l.lik_fecha_negocio >= DATEADD(DAY, -7, @hoy)
              AND l.lik_fecha_negocio < @hoy
        ) u
        WHERE u.orden = 1 AND u.lik_estado = 'ERROR'
        ORDER BY u.lik_fecha_negocio, u.lik_codigo_tie;

    OPEN pendientes;
    FETCH NEXT FROM pendientes INTO @dia, @tienda;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @dia_txt = CONVERT(CHAR(8), @dia, 112);

        IF @tienda = 0
            EXEC vta.rvd_ImportarVentaRanking @fecha = @dia_txt, @negocio_filtro = 3;
        ELSE
            EXEC vta.rvd_ImportarVentaRanking @fecha = @dia_txt, @tienda_filtro = @tienda;

        FETCH NEXT FROM pendientes INTO @dia, @tienda;
    END;
    CLOSE pendientes;
    DEALLOCATE pendientes;
END;
GO

SET NOEXEC OFF;
GO

-- ─── Control: un solo job del ranking, con el reintento en su comando; SP sin @minutos_max ─
SELECT j.name AS job, j.enabled AS habilitado,
       CASE WHEN s.command LIKE N'%rvd_ReintentarDiasPendientes%' THEN 1 ELSE 0 END AS incluye_reintento
FROM msdb.dbo.sysjobs j
JOIN msdb.dbo.sysjobsteps s ON s.job_id = j.job_id
WHERE j.name LIKE N'sm_backoffice - Ranking ventas%';

SELECT CASE WHEN EXISTS (SELECT 1 FROM sm_backoffice.sys.parameters
                         WHERE object_id = OBJECT_ID(N'sm_backoffice.vta.rvd_ReintentarDiasPendientes')
                           AND name = N'@minutos_max') THEN 1 ELSE 0 END AS sp_tiene_minutos_max;
GO
