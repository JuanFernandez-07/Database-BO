-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN EL SERVIDOR ON PREMISE, base ALOHA ███   — NO en Azure ni en KIO
-- 11 · Exportar a CSV las facturas GT de las tiendas 136 y 168, del 13 al 31 de diciembre de 2025
--
-- Solo lectura. Para el LY de esas dos tiendas: su servidor ya no guarda esos días (el 07 las leyó
-- SIN_DATOS: la 136 los 14 días, la 168 once). ALOHA sí los tiene.
-- Misma consulta que la Parte A.1 del script 12 (V2): una fila por factura (1 = factura, 10 = reembolso),
-- con la propina del check (GNDITEM item 999323), más la fecha porque son varios días.
-- Trae también los días que ya están cargados (13, 14, 24, 25 y 31; y 17, 23 y 30 de la 168): la carga
-- los usa para comprobar que ALOHA cuadra con lo cargado antes de grabar nada, y no los reemplaza.
--
-- Facturas anuladas: si dbo.Invoice tiene la columna IsVoid se excluyen, igual que la importación diaria
-- (SP_ObtenerVentaRankingGT en KIO). La pestaña Messages dice si se aplicó el filtro.
--
-- Cómo correrlo:
--   1. Ejecutar completo en ALOHA on premise (~26,500 filas).
--   2. Guardar el resultado como CSV CON encabezados, separado por comas:
--        fecha,tienda,tipo,caja,check_number,taxable,iva,total,propina_check,sysdate
--   3. Pasar la ruta del CSV para generar la carga (12).
-- La base está en un nivel de compatibilidad viejo: sin TRY_CONVERT ni inicialización en el DECLARE.
-- ════════════════════════════════════════════════════════════════════════════════════
USE ALOHA;
GO
SET NOCOUNT ON;

DECLARE @filtro_anuladas NVARCHAR(200);
DECLARE @sql NVARCHAR(4000);

SET @filtro_anuladas = N'';
IF COL_LENGTH('dbo.Invoice', 'IsVoid') IS NOT NULL
BEGIN
    SET @filtro_anuladas = N'
  AND (i.IsVoid = 0 OR i.IsVoid IS NULL)';
    PRINT 'dbo.Invoice tiene IsVoid: se excluyen las facturas anuladas.';
END
ELSE
    PRINT 'dbo.Invoice no tiene IsVoid: se exportan todas las facturas (igual que el script 12).';

-- Propina por check: se agrega una sola vez (sin una lectura de GNDITEM por factura).
SET @sql = N'
SELECT CONVERT(CHAR(8), i.DateOfBusiness, 112) AS fecha,
       LTRIM(RTRIM(i.tiendaID))                AS tienda,
       LTRIM(RTRIM(i.DocTypeId))               AS tipo,
       i.TermId                                AS caja,
       i.CheckNumber                           AS check_number,
       i.TaxableAmount                         AS taxable,
       i.TotalTax                              AS iva,
       i.TotalTxn                              AS total,
       ISNULL(p.propina, 0)                    AS propina_check,
       CONVERT(CHAR(19), i.SysDate, 120)       AS sysdate
FROM dbo.Invoice i
LEFT JOIN (
    SELECT CONVERT(VARCHAR(10), CONVERT(INT, g.unit)) AS unidad,
           CONVERT(CHAR(8), g.dob, 112)              AS dia,
           g.[check]                                 AS cheque,
           SUM(g.discpric)                           AS propina
    FROM dbo.GNDITEM g
    WHERE g.unit IN (136, 168)
      AND g.dob >= ''20251213'' AND g.dob < ''20260101''
      AND g.item = 999323
    GROUP BY CONVERT(VARCHAR(10), CONVERT(INT, g.unit)), CONVERT(CHAR(8), g.dob, 112), g.[check]
) p
  ON  p.unidad = LTRIM(RTRIM(i.tiendaID))
  AND p.dia    = CONVERT(CHAR(8), i.DateOfBusiness, 112)
  AND p.cheque = i.CheckNumber
WHERE i.DateOfBusiness >= ''20251213'' AND i.DateOfBusiness < ''20260101''
  AND LTRIM(RTRIM(i.tiendaID)) IN (''136'', ''168'')
  AND LTRIM(RTRIM(i.DocTypeId)) IN (''1'', ''10'')' + @filtro_anuladas + N'
ORDER BY fecha, tienda, check_number;';

EXEC sp_executesql @sql;
