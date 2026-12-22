-- ════════════════════════════════════════════════════════════════════════════════════
-- 03 · JOBS (msdb) — Azure, SQL Server Agent del servidor de sm_backoffice
-- Ejecutar completo, DESPUÉS del COMMIT del 02 (si falta, la verificación previa lo detiene).
--
-- Qué hace:
--   1. Crea el job "sm_backoffice - Ranking ventas (reintentos)": cada 30 min (:07 y :37),
--      EXEC vta.rvd_ReintentarDiasPendientes @minutos_max = 10;
--   2. Quita el reintento del job "(importacion)": queda solo con la venta de hoy (y la de ayer antes de las 4 a. m.).
-- Los procedimientos de SQL Agent no van en transacción: cada paso es idempotente (el job de reintentos
-- se borra y se vuelve a crear) y el control final muestra cómo quedaron los dos jobs.
--
-- Qué revisar en el control: dos jobs habilitados.
--   (importacion)  cada 15 min, el comando NO incluye ReintentarDiasPendientes.
--   (reintentos)   cada 30 min desde 00:07 (desde = 700).
-- ⚠ Después de esto NO volver a correr Produccion V2/03: devolvería el reintento al job de importación.
-- ════════════════════════════════════════════════════════════════════════════════════
USE msdb;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
DECLARE @error NVARCHAR(400) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN NOT EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'sm_backoffice - Ranking ventas (importacion)')
            THEN N'No existe el job "sm_backoffice - Ranking ventas (importacion)" (Produccion V2/03)'
        WHEN NOT EXISTS (SELECT 1 FROM dbo.sysjobsteps s
                         JOIN dbo.sysjobs j ON j.job_id = s.job_id
                         WHERE j.name = N'sm_backoffice - Ranking ventas (importacion)'
                           AND s.step_name = N'Importar venta')
            THEN N'El job de importación no tiene el paso "Importar venta"'
        WHEN NOT EXISTS (SELECT 1 FROM sm_backoffice.sys.parameters
                         WHERE object_id = OBJECT_ID(N'sm_backoffice.vta.rvd_ReintentarDiasPendientes')
                           AND name = N'@minutos_max')
            THEN N'Falta el 02 (o su COMMIT): el SP no tiene @minutos_max'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

-- ─── 1. Job nuevo de reintentos (si existe, se borra y se vuelve a crear) ───────────
-- Mismo dueño que el job de importación (mismos permisos: linked server de KIO y sm_backoffice).
DECLARE @dueno SYSNAME = (SELECT SUSER_SNAME(owner_sid) FROM dbo.sysjobs
                          WHERE name = N'sm_backoffice - Ranking ventas (importacion)');

IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'sm_backoffice - Ranking ventas (reintentos)')
    EXEC dbo.sp_delete_job @job_name = N'sm_backoffice - Ranking ventas (reintentos)', @delete_unused_schedule = 1;

EXEC dbo.sp_add_job
    @job_name = N'sm_backoffice - Ranking ventas (reintentos)',
    @description = N'Ranking de Ventas: reintenta los días anteriores (hasta 7) cuya última lectura por KIO falló. Separado del job de importación para que una tienda colgada no atrase la venta de hoy (Produccion V3).',
    @owner_login_name = @dueno;

EXEC dbo.sp_add_jobstep
    @job_name = N'sm_backoffice - Ranking ventas (reintentos)',
    @step_name = N'Reintentar dias pendientes',
    @subsystem = N'TSQL',
    @database_name = N'sm_backoffice',
    @command = N'EXEC vta.rvd_ReintentarDiasPendientes @minutos_max = 10;';

EXEC dbo.sp_add_schedule
    @schedule_name = N'Ranking ventas (reintentos) - cada 30 minutos',
    @freq_type = 4,              -- diario
    @freq_interval = 1,
    @freq_subday_type = 4,       -- minutos
    @freq_subday_interval = 30,
    @active_start_time = 700;    -- 00:07 → corre a las :07 y :37 (desfasado de la importación)

EXEC dbo.sp_attach_schedule
    @job_name = N'sm_backoffice - Ranking ventas (reintentos)',
    @schedule_name = N'Ranking ventas (reintentos) - cada 30 minutos';

EXEC dbo.sp_add_jobserver
    @job_name = N'sm_backoffice - Ranking ventas (reintentos)';
GO

-- ─── 2. Job de importación: quitar el reintento del paso ────────────────────────────
-- Si el job está corriendo, termina su corrida actual con el comando anterior; el cambio aplica desde la siguiente.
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
EXEC vta.rvd_ImportarVentaRanking;';

EXEC dbo.sp_update_job
    @job_name = N'sm_backoffice - Ranking ventas (importacion)',
    @description = N'Ranking de Ventas: trae la venta de GT/SV/USA por KIO y graba un bloque por tienda en vta.rvt_rvd_resumen_venta_diaria. Los reintentos de días anteriores van en el job "(reintentos)".';
GO

SET NOEXEC OFF;
GO

-- ─── Control: los dos jobs, con su comando, horario y próxima ejecución ─────────────
SELECT j.name AS job, j.enabled AS habilitado, SUSER_SNAME(j.owner_sid) AS dueno,
       s.step_name AS paso, s.command AS comando,
       sc.name AS horario, sc.freq_subday_interval AS cada_minutos, sc.active_start_time AS desde,
       ja.next_scheduled_run_date AS proxima_ejecucion
FROM dbo.sysjobs j
JOIN dbo.sysjobsteps s ON s.job_id = j.job_id
LEFT JOIN dbo.sysjobschedules js ON js.job_id = j.job_id
LEFT JOIN dbo.sysschedules sc ON sc.schedule_id = js.schedule_id
LEFT JOIN dbo.sysjobactivity ja
       ON ja.job_id = j.job_id
      AND ja.session_id = (SELECT MAX(session_id) FROM dbo.syssessions)
WHERE j.name LIKE N'sm_backoffice - Ranking ventas%'
ORDER BY j.name;
GO
