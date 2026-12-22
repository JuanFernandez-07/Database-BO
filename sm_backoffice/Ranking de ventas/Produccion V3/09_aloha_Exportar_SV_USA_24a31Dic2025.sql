-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN EL SERVIDOR ON PREMISE, base ALOHA ███   — NO en Azure ni en KIO
-- 09 · Exportar a CSV la venta de SV y USA del 24 al 31 de diciembre de 2025
--
-- Solo lectura. Misma consulta que la Parte A del script 13 (V2), con otras fechas.
-- Para el LY de SV y USA del 26 al 30/12 (no cargados) y para completar las tiendas de SV que faltan
-- el 24, 25 y 31/12. La carga (siguiente script, se genera desde el CSV) solo graba los (día, tienda)
-- que todavía no tienen venta: lo ya cargado esos días no se reemplaza.
--
-- Cómo correrlo:
--   1. Ejecutar completo en ALOHA on premise.
--   2. Guardar el resultado como CSV CON encabezados, separado por comas:
--        fecha,tienda,check_number,venta,caja,hora_cierre,minuto_cierre
--      Guardarlo FUERA del repo (p. ej. Descargas) y pasar la ruta para generar la carga.
-- La base está en un nivel de compatibilidad viejo: sin TRY_CONVERT.
-- ════════════════════════════════════════════════════════════════════════════════════
USE ALOHA;
GO

SELECT CONVERT(CHAR(8), g.dob, 112)                                                      AS fecha,
       g.unit                                                                            AS tienda,
       g.[check]                                                                         AS check_number,
       SUM(CASE WHEN g.type = 52 AND ISNULL(g.typeid, 0) <> 74 THEN g.amount ELSE 0 END) AS venta,
       MAX(CASE WHEN g.type = 44 THEN g.typeid2 END)                                     AS caja,
       MAX(g.closehour)                                                                  AS hora_cierre,
       MAX(g.closemin)                                                                   AS minuto_cierre
FROM dbo.GNDSALE g
WHERE g.dob >= '20251224' AND g.dob < '20260101'
  AND g.type IN (44, 52)
  AND g.unit IN (503150,503151,503152,503153,503154,503155,503157,503160,503161,503163,503164,503165,1001,1002,1003)
GROUP BY g.dob, g.unit, g.[check]
HAVING SUM(CASE WHEN g.type = 52 THEN 1 ELSE 0 END) > 0
ORDER BY g.dob, g.unit, g.[check];

-- Control rápido (opcional): checks y venta por día y tienda; comparar contra el CSV.
SELECT CONVERT(CHAR(8), g.dob, 112) AS fecha, g.unit AS tienda, COUNT(DISTINCT g.[check]) AS checks,
       SUM(CASE WHEN g.type = 52 AND ISNULL(g.typeid, 0) <> 74 THEN g.amount ELSE 0 END) AS venta
FROM dbo.GNDSALE g
WHERE g.dob >= '20251224' AND g.dob < '20260101'
  AND g.type IN (44, 52)
  AND g.unit IN (503150,503151,503152,503153,503154,503155,503157,503160,503161,503163,503164,503165,1001,1002,1003)
GROUP BY g.dob, g.unit
ORDER BY g.dob, g.unit;
