-- ════════════════════════════════════════════════════════════════════════════════════
-- 01 · CONTROL PREVIO (SOLO LECTURA) — Azure, servidor de sm_backoffice
-- Ejecutar completo. No escribe nada.
--
-- Contexto (Produccion V3): el job de importación tarda 70-102 min en horario de tiendas porque
-- reintenta los días con ERROR y la tienda 155 se cuelga ~15 min por día. V3 separa el reintento
-- en su propio job con límite de tiempo. Orden: 01 → 02 (+ COMMIT) → 03 → 04 (1-2 h después).
-- 05 (KIO) y 06: corrigen la causa de la 155 (cruce lento con su GNDITEM) y recuperan sus días.
--
-- Qué revisar:
--   A: sp_actual_tiene_minutos_max = 0 y job_incluye_reintento = 1 (todavía no aplicado).
--   B: días pendientes de reintento (la 155 debería salir con varios días).
--   C: sin filas = el job no está corriendo → seguir con el 02.
--      Si "ejecutando" muestra rvd_ReintentarDiasPendientes, el 02 se quedaría esperando (puede ser > 1 h).
--      Esperar, o detener el job (es seguro: la tienda en curso se revierte y lo ya grabado se queda):
--        EXEC msdb.dbo.sp_stop_job @job_name = N'sm_backoffice - Ranking ventas (importacion)';
--      y correr el 02 enseguida.
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_backoffice;
GO

SELECT @@TRANCOUNT AS trancount_debe_ser_0;

-- ─── A. Estado actual: ¿ya se aplicó? ───────────────────────────────────────────────
SELECT
    CASE WHEN EXISTS (SELECT 1 FROM sys.parameters
                      WHERE object_id = OBJECT_ID('vta.rvd_ReintentarDiasPendientes')
                        AND name = N'@minutos_max') THEN 1 ELSE 0 END AS sp_actual_tiene_minutos_max,
    CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysjobsteps s
                      JOIN msdb.dbo.sysjobs j ON j.job_id = s.job_id
                      WHERE j.name = N'sm_backoffice - Ranking ventas (importacion)'
                        AND s.command LIKE N'%rvd_ReintentarDiasPendientes%') THEN 1 ELSE 0 END AS job_incluye_reintento,
    CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysjobs
                      WHERE name = N'sm_backoffice - Ranking ventas (reintentos)') THEN 1 ELSE 0 END AS existe_job_reintentos;

-- ─── B. Días pendientes de reintento (última lectura = ERROR, últimos 7 días) ──────
WITH pendientes AS (
    SELECT u.lik_fecha_negocio AS dia, u.lik_codigo_tie AS tienda, u.lik_ejecucion AS ultimo_intento,
           u.lik_segundos, u.lik_mensaje
    FROM (
        SELECT l.lik_fecha_negocio, l.lik_codigo_tie, l.lik_estado, l.lik_ejecucion, l.lik_segundos, l.lik_mensaje,
               ROW_NUMBER() OVER (PARTITION BY l.lik_fecha_negocio, l.lik_codigo_tie
                                  ORDER BY l.lik_ejecucion DESC, l.lik_id DESC) AS orden
        FROM vta.rvt_lik_log_importacion_kio l WITH (NOLOCK)
        WHERE l.lik_fecha_negocio >= DATEADD(DAY, -7, CAST(GETDATE() AS DATE))
          AND l.lik_fecha_negocio < CAST(GETDATE() AS DATE)
    ) u
    WHERE u.orden = 1 AND u.lik_estado = 'ERROR'
)
SELECT tienda, dia, ultimo_intento, lik_segundos AS segundos_ultimo_intento, LEFT(lik_mensaje, 100) AS ultimo_error
FROM pendientes
ORDER BY tienda, dia DESC;

-- ─── C. ¿El job de importación está corriendo ahora y qué ejecuta? ──────────────────
SELECT j.name AS job, ja.start_execution_date AS corriendo_desde,
       r.status, r.wait_type, r.total_elapsed_time / 60000 AS minutos_en_la_sentencia,
       SUBSTRING(t.text, 1, 150) AS ejecutando
FROM msdb.dbo.sysjobactivity ja
JOIN msdb.dbo.sysjobs j ON j.job_id = ja.job_id
LEFT JOIN sys.dm_exec_sessions s
       ON s.program_name LIKE N'%' + CONVERT(NVARCHAR(34), CONVERT(BINARY(16), j.job_id), 1) + N'%'
LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
WHERE j.name LIKE N'sm_backoffice - Ranking ventas%'
  AND ja.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
  AND ja.start_execution_date IS NOT NULL
  AND ja.stop_execution_date IS NULL;
GO
