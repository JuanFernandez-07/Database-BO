-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN EL SERVIDOR ON PREMISE, base ALOHA ███   — NO en Azure ni en KIO
-- 13 · Exportar a CSV lo que falta para que el LY de diciembre de 2025 siga las reglas del Ranking
--
-- Solo lectura. Dos exports, cada uno a su CSV (con encabezados, separado por comas). Guardarlos FUERA
-- del repo y pasar la ruta para generar las cargas.
--
--   PARTE 1 · SV y USA del 25/12/2025 → navidad_sv_usa.csv (unas 5,000 filas)
--     Ese día se cargó como total del día, antes de los bloques: se rehace en bloques de 15 min (14).
--     Misma consulta que el 09, solo el 25/12.
--     Columnas: fecha,tienda,check_number,venta,caja,hora_cierre,minuto_cierre
--
--   PARTE 2 · Propina GT por check, del 13 al 31/12/2025 → propina_gt.csv
--     La regla del Ranking descuenta la propina del check (GNDITEM item 999323). El GNDITEM de cada tienda
--     ya no guarda esos días, así que lo leído por KIO quedó sin descontarla. La carga (15) vuelve a leer
--     las facturas por KIO, igual que el día a día, y les pone la propina de aquí.
--     Sin la 136 ni la 168 (ya cargadas desde ALOHA con el 12).
--     Columnas: fecha,tienda,check_number,propina
--
-- Cómo correrlo: seleccionar UNA parte y ejecutarla; guardar su resultado; luego la otra.
-- El control de la Parte 2 (opcional) es para comparar con lo que traiga la carga.
-- ════════════════════════════════════════════════════════════════════════════════════
USE ALOHA;
GO

-- ═══ PARTE 1 · SV y USA, 25/12/2025 ═════════════════════════════════════════════════
SELECT CONVERT(CHAR(8), g.dob, 112)                                                      AS fecha,
       g.unit                                                                            AS tienda,
       g.[check]                                                                         AS check_number,
       SUM(CASE WHEN g.type = 52 AND ISNULL(g.typeid, 0) <> 74 THEN g.amount ELSE 0 END) AS venta,
       MAX(CASE WHEN g.type = 44 THEN g.typeid2 END)                                     AS caja,
       MAX(g.closehour)                                                                  AS hora_cierre,
       MAX(g.closemin)                                                                   AS minuto_cierre
FROM dbo.GNDSALE g
WHERE g.dob >= '20251225' AND g.dob < '20251226'
  AND g.type IN (44, 52)
  AND g.unit IN (503150,503151,503152,503153,503154,503155,503157,503160,503161,503163,503164,503165,1001,1002,1003)
GROUP BY g.dob, g.unit, g.[check]
HAVING SUM(CASE WHEN g.type = 52 THEN 1 ELSE 0 END) > 0
ORDER BY g.dob, g.unit, g.[check];
GO

-- ═══ PARTE 2 · Propina GT por check, 13 al 31/12/2025 ══════════════════════════════
-- Tiendas GT: código menor a 1000 (SV son 5031xx y USA 100x).
SELECT CONVERT(CHAR(8), g.dob, 112) AS fecha,
       CONVERT(INT, g.unit)         AS tienda,
       g.[check]                    AS check_number,
       SUM(g.discpric)              AS propina
FROM dbo.GNDITEM g
WHERE g.dob >= '20251213' AND g.dob < '20260101'
  AND g.item = 999323
  AND g.unit < 1000
  AND g.unit NOT IN (136, 168)
GROUP BY CONVERT(CHAR(8), g.dob, 112), CONVERT(INT, g.unit), g.[check]
HAVING SUM(g.discpric) <> 0
ORDER BY fecha, tienda, check_number;
GO

-- Control opcional de la Parte 2: tiendas, checks y propina por día.
SELECT CONVERT(CHAR(8), g.dob, 112) AS fecha, COUNT(DISTINCT g.unit) AS tiendas,
       COUNT(DISTINCT CONVERT(VARCHAR(10), CONVERT(INT, g.unit)) + '-' + CONVERT(VARCHAR(20), g.[check])) AS checks,
       SUM(g.discpric) AS propina
FROM dbo.GNDITEM g
WHERE g.dob >= '20251213' AND g.dob < '20260101'
  AND g.item = 999323
  AND g.unit < 1000
  AND g.unit NOT IN (136, 168)
GROUP BY CONVERT(CHAR(8), g.dob, 112)
ORDER BY fecha;
