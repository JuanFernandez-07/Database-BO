-- ════════════════════════════════════════════════════════════════════════════════════
-- 02 · SP vta.rvd_ReintentarDiasPendientes — Azure, base sm_backoffice
--
-- Cómo correrlo:
--   1. Ventana NUEVA, conectada a sm_backoffice de PRODUCCIÓN. Ejecutar completo.
--   2. Corre en transacción y NO confirma solo. Revisar el control del final:
--      tiene_minutos_max = 1 y transaccion_abierta = 1.
--   3. En LA MISMA ventana: COMMIT TRANSACTION; (o ROLLBACK TRANSACTION; si algo no cuadra).
--   4. SELECT @@TRANCOUNT; debe dar 0.
--   ⚠ Mientras la transacción esté abierta, el job que llame a este SP queda esperando: confirmar enseguida.
--
-- Qué cambia: mismo SP, con parámetro nuevo @minutos_max = 10.
--   * Una tienda que falla no se vuelve a intentar en la misma corrida.
--   * No arranca reintentos nuevos después de @minutos_max; lo que falte queda para la siguiente corrida.
--   * Primero va la tienda que lleva más tiempo sin reintentarse.
-- Reemplaza la sección 5 de Produccion V2/06. Idempotente (CREATE OR ALTER).
-- Siguiente paso: 03 (msdb), después del COMMIT.
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_backoffice;
GO
SET XACT_ABORT ON;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
DECLARE @error NVARCHAR(400) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN OBJECT_ID('vta.rvd_ImportarVentaRanking', 'P') IS NULL
            THEN N'No existe vta.rvd_ImportarVentaRanking (Produccion V2/10)'
        WHEN OBJECT_ID('vta.rvd_ReintentarDiasPendientes', 'P') IS NULL
            THEN N'No existe vta.rvd_ReintentarDiasPendientes (Produccion V2/06)'
        WHEN COL_LENGTH('vta.rvt_lik_log_importacion_kio', 'lik_id') IS NULL
            THEN N'No existe vta.rvt_lik_log_importacion_kio.lik_id'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

-- ─── Reintento de días anteriores (con límite de tiempo y una vez por tienda) ───────
-- Lo llama el job "sm_backoffice - Ranking ventas (reintentos)". Vuelve a leer los (día, tienda) de los
-- últimos 7 días cuya última lectura fue ERROR. Tienda 0 = falla general de USA (se reintenta el negocio 3).
--   * Una tienda que falla no se vuelve a intentar en la misma corrida; si responde, sigue con sus otros días.
--   * No arranca un reintento nuevo después de @minutos_max (uno ya iniciado no se interrumpe).
--   * Turno: primero la tienda reintentada hace más tiempo; dentro de la tienda, del día más reciente al más viejo.
CREATE OR ALTER PROCEDURE vta.rvd_ReintentarDiasPendientes
    @minutos_max INT = 10   -- no se inicia un reintento nuevo después de estos minutos
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @hoy    DATE         = CAST(GETDATE() AS DATE);
    DECLARE @limite DATETIME2(0) = DATEADD(MINUTE, @minutos_max, SYSDATETIME());

    -- Pendientes: la última lectura de ese (día, tienda) fue ERROR.
    DROP TABLE IF EXISTS #pendientes;
    SELECT u.lik_fecha_negocio AS dia, u.lik_codigo_tie AS tienda, u.lik_ejecucion AS ultimo_intento
    INTO #pendientes
    FROM (
        SELECT l.lik_fecha_negocio, l.lik_codigo_tie, l.lik_estado, l.lik_ejecucion,
               ROW_NUMBER() OVER (PARTITION BY l.lik_fecha_negocio, l.lik_codigo_tie
                                  ORDER BY l.lik_ejecucion DESC, l.lik_id DESC) AS orden
        FROM vta.rvt_lik_log_importacion_kio l
        WHERE l.lik_fecha_negocio >= DATEADD(DAY, -7, @hoy)
          AND l.lik_fecha_negocio < @hoy
    ) u
    WHERE u.orden = 1 AND u.lik_estado = 'ERROR';

    DROP TABLE IF EXISTS #cola;
    SELECT p.dia, p.tienda, MIN(p.ultimo_intento) OVER (PARTITION BY p.tienda) AS turno_tienda
    INTO #cola
    FROM #pendientes p;

    DECLARE @fallidas TABLE (tienda INT PRIMARY KEY);
    DECLARE @dia DATE, @tienda INT, @dia_txt CHAR(8), @antes BIGINT;

    DECLARE pendientes CURSOR LOCAL FAST_FORWARD FOR
        SELECT dia, tienda FROM #cola ORDER BY turno_tienda, tienda, dia DESC;

    OPEN pendientes;
    FETCH NEXT FROM pendientes INTO @dia, @tienda;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        -- Límite de tiempo: lo que falte queda para la siguiente corrida.
        IF SYSDATETIME() >= @limite
            BREAK;

        -- Una tienda que ya falló en esta corrida no se vuelve a intentar.
        IF NOT EXISTS (SELECT 1 FROM @fallidas WHERE tienda = @tienda)
        BEGIN
            SET @dia_txt = CONVERT(CHAR(8), @dia, 112);
            SET @antes   = ISNULL((SELECT MAX(lik_id) FROM vta.rvt_lik_log_importacion_kio), 0);

            BEGIN TRY
                IF @tienda = 0
                    EXEC vta.rvd_ImportarVentaRanking @fecha = @dia_txt, @negocio_filtro = 3;
                ELSE
                    EXEC vta.rvd_ImportarVentaRanking @fecha = @dia_txt, @tienda_filtro = @tienda;

                -- ¿La lectura de esta tienda terminó en ERROR? (la registra vta.rvd_ImportarVentaRanking)
                IF EXISTS (SELECT 1
                           FROM vta.rvt_lik_log_importacion_kio l
                           WHERE l.lik_id > @antes
                             AND l.lik_fecha_negocio = @dia
                             AND l.lik_estado = 'ERROR'
                             AND (@tienda = 0 OR l.lik_codigo_tie = @tienda))
                    INSERT INTO @fallidas (tienda) VALUES (@tienda);
            END TRY
            BEGIN CATCH
                -- Error fuera del control de vta.rvd_ImportarVentaRanking (p. ej. el linked server de KIO):
                -- se da por fallida la tienda y se sigue con las demás.
                IF @@TRANCOUNT > 0 ROLLBACK;
                IF NOT EXISTS (SELECT 1 FROM @fallidas WHERE tienda = @tienda)
                    INSERT INTO @fallidas (tienda) VALUES (@tienda);
            END CATCH;
        END;

        FETCH NEXT FROM pendientes INTO @dia, @tienda;
    END;
    CLOSE pendientes;
    DEALLOCATE pendientes;
END;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: tiene_minutos_max = 1 y transaccion_abierta = 1 → COMMIT TRANSACTION;
SELECT
    CASE WHEN EXISTS (SELECT 1 FROM sys.parameters
                      WHERE object_id = OBJECT_ID('vta.rvd_ReintentarDiasPendientes')
                        AND name = N'@minutos_max') THEN 1 ELSE 0 END AS tiene_minutos_max,
    @@TRANCOUNT AS transaccion_abierta;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0
