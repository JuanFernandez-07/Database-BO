-- ════════════════════════════════════════════════════════════════════════════════════
-- 04 · SEGUIMIENTO (SOLO LECTURA) — Azure, servidor de sm_backoffice
-- Ejecutar completo 1-2 horas después del 03. No escribe nada.
--
-- Qué revisar:
--   A: (importacion) dura ~5-10 min y aparece cada 15 min, sin saltos.
--   B: (reintentos) dura <= ~25 min (10 de límite + un intento colgado de ~15) y aparece cada 30 min.
--   C: cada tienda con error aparece como máximo una vez por corrida del job de reintentos.
--   D: casi todas las tiendas tienen una lectura OK de hoy de hace menos de ~20 min.
-- ════════════════════════════════════════════════════════════════════════════════════
USE msdb;
GO

-- ─── A y B. Duración de cada corrida de los dos jobs (últimas 6 horas) ──────────────
SELECT j.name AS job,
       msdb.dbo.agent_datetime(h.run_date, h.run_time) AS inicio,
       (h.run_duration / 10000) * 60 + (h.run_duration / 100 % 100) AS minutos,
       h.run_duration % 100 AS segundos,
       CASE h.run_status WHEN 1 THEN 'OK' WHEN 0 THEN 'FALLO' WHEN 3 THEN 'CANCELADO'
                         ELSE CAST(h.run_status AS VARCHAR(5)) END AS estado
FROM dbo.sysjobhistory h
JOIN dbo.sysjobs j ON j.job_id = h.job_id
WHERE j.name LIKE N'sm_backoffice - Ranking ventas%'
  AND h.step_id = 0
  AND msdb.dbo.agent_datetime(h.run_date, h.run_time) >= DATEADD(HOUR, -6, GETDATE())
ORDER BY j.name, inicio DESC;
GO

USE sm_backoffice;
GO

-- ─── C. Reintentos de días anteriores (últimas 6 horas) ─────────────────────────────
SELECT lik_ejecucion, lik_fecha_negocio, lik_codigo_tie AS tienda, lik_estado, lik_segundos,
       LEFT(lik_mensaje, 100) AS mensaje
FROM vta.rvt_lik_log_importacion_kio WITH (NOLOCK)
WHERE lik_ejecucion >= DATEADD(HOUR, -6, GETDATE())
  AND lik_fecha_negocio < CAST(GETDATE() AS DATE)
ORDER BY lik_ejecucion DESC;

-- ─── D. Venta de hoy: última lectura buena por tienda ───────────────────────────────
SELECT lik_codigo_tie AS tienda,
       MAX(CASE WHEN lik_estado = 'OK' THEN lik_ejecucion END) AS ultima_lectura_ok,
       DATEDIFF(MINUTE, MAX(CASE WHEN lik_estado = 'OK' THEN lik_ejecucion END), SYSDATETIME()) AS minutos_desde_ok
FROM vta.rvt_lik_log_importacion_kio WITH (NOLOCK)
WHERE lik_fecha_negocio = CAST(GETDATE() AS DATE)
  AND lik_codigo_tie <> 0
GROUP BY lik_codigo_tie
ORDER BY minutos_desde_ok DESC;
GO
