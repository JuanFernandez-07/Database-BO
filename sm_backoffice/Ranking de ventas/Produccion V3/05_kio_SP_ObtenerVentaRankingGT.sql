-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN KIO (10.138.58.142), base sm_pos ███   — NO en Azure
-- 05 · SP_ObtenerVentaRankingGT con OPTION (HASH JOIN)
--
-- Problema: en la tienda 155 la consulta del Ranking (facturas + propina del GNDITEM local, 2.6 millones
-- de filas) se cuelga más de 15 min y termina en error desde ~06/12. Por separado, las facturas
-- responden al instante y la propina en ~30 s: lo lento es el cruce (el servidor de la tienda elige un plan
-- que recorre el GNDITEM por cada factura). Con OPTION (HASH JOIN) lo recorre una sola vez.
-- Validado el 14/12/2026 con la 155 del 13/12: 1,076 facturas, Q107,022.50, propina Q5,790.93.
--
-- Qué cambia: SOLO la línea OPTION (HASH JOIN) al final de la consulta remota. Mismas columnas y mismos
-- datos: en Azure no cambia nada. Aplica a todas las tiendas de GT.
--
-- Cómo correrlo:
--   1. Que no haya lecturas colgadas de la 155 (consulta de sesiones del Ranking en Azure, sin filas).
--   2. Ventana NUEVA en KIO, base sm_pos. Ejecutar completo: corre en transacción y NO confirma solo.
--   3. Revisar el control: tiene_hash_join = 1 y transaccion_abierta = 1.
--   4. En LA MISMA ventana: COMMIT TRANSACTION; enseguida (mientras esté abierta, la importación espera).
--   5. Prueba (abajo, comentada): la 155 del 13/12 debe devolver 1,076 filas en ~30 s.
-- Siguiente paso: 06 (Azure), recuperar los días de la 155.
-- Volver atrás: correr la sección GT de Produccion/06_kio_SP_ObtenerVentaRanking.sql (versión sin el hint).
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_pos;
GO
SET XACT_ABORT ON;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
-- La versión actual debe ser la del repo (Produccion/06): facturas de DBFISCAL_GT + propina ITEM 999323.
DECLARE @definicion NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'dbo.SP_ObtenerVentaRankingGT'));
DECLARE @error NVARCHAR(400) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN DB_NAME() <> N'sm_pos'
            THEN N'La ventana no está en la base sm_pos de KIO'
        WHEN @definicion IS NULL
            THEN N'No existe dbo.SP_ObtenerVentaRankingGT (Produccion/06)'
        WHEN @definicion NOT LIKE N'%DBFISCAL_GT%' OR @definicion NOT LIKE N'%999323%'
            THEN N'La versión actual de dbo.SP_ObtenerVentaRankingGT no es la del repo: revisarla antes de reemplazarla'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

-- ─── GT ─────────────────────────────────────────────────────────────────────────────
-- Facturas de DBFISCAL_GT.dbo.Invoice (sin anuladas) + propina del check desde el GNDITEM de la
-- propia tienda (sm_pos.dbo.GNDITEM, ITEM 999323). La propina viene por CHECK: si un check tiene
-- varias facturas, Azure la reparte. Si la tienda aún no cargó la línea en GNDITEM, viene en 0 y la
-- siguiente corrida la toma (cada corrida recalcula el día completo).
-- OPTION (HASH JOIN): la propina se agrupa una sola vez y se cruza con las facturas. Sin el hint, en
-- tiendas con GNDITEM grande (155: 2.6 millones de filas) el plan recorría el GNDITEM por cada factura.
CREATE OR ALTER PROCEDURE [dbo].[SP_ObtenerVentaRankingGT]
    @ip_tienda NVARCHAR(128),
    @fecha     CHAR(8)          -- YYYYMMDD
AS
BEGIN
    SET NOCOUNT ON;

    IF @fecha NOT LIKE '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
        THROW 50001, 'Fecha inválida: formato YYYYMMDD.', 1;

    DECLARE @sql NVARCHAR(MAX);
    DECLARE @sqlRemoto NVARCHAR(MAX);

    SET @sqlRemoto = N'
        SELECT
            i.[DocTypeId],
            i.[TermId],
            i.[DateOfBusiness],
            i.[CheckNumber],
            i.[TaxableAmount],
            i.[TotalTax],
            i.[TotalTxn],
            ISNULL(p.[Propina], 0) AS [PropinaCheck],
            i.[SysDate],
            i.[GUID]
        FROM [DBFISCAL_GT].[dbo].[Invoice] i WITH (NOLOCK)
        LEFT JOIN (
            -- En algunas tiendas (115, 130) GNDITEM tiene columnas nvarchar: se convierten.
            SELECT TRY_CAST([CHECK] AS int) AS [CHECK],
                   SUM(TRY_CAST([DISCPRIC] AS decimal(18, 4))) AS [Propina]
            FROM [sm_pos].[dbo].[GNDITEM] WITH (NOLOCK)
            WHERE [LC_DOB] = ''' + @fecha + N'''
              AND TRY_CAST([ITEM] AS int) = 999323
            GROUP BY TRY_CAST([CHECK] AS int)
        ) p ON p.[CHECK] = i.[CheckNumber]
        WHERE i.[DateOfBusiness] = ''' + @fecha + N'''
          AND (i.[IsVoid] = 0 OR i.[IsVoid] IS NULL)
        OPTION (HASH JOIN)';

    SET @sql = N'SELECT * FROM OPENQUERY(' + QUOTENAME(@ip_tienda) + N', ''' + REPLACE(@sqlRemoto, '''', '''''') + N''');';

    EXEC sp_executesql @sql;
END;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: tiene_hash_join = 1 y transaccion_abierta = 1 → COMMIT TRANSACTION;
SELECT
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'dbo.SP_ObtenerVentaRankingGT')) LIKE N'%OPTION (HASH JOIN)%'
         THEN 1 ELSE 0 END AS tiene_hash_join,
    @@TRANCOUNT AS transaccion_abierta;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0

-- ─── Prueba, DESPUÉS del COMMIT (solo lectura) ─────────────────────────────────────
-- 155 del 13/12: 1,076 filas en ~30 s (antes: más de 15 min y error).
-- EXEC dbo.SP_ObtenerVentaRankingGT N'192.168.180.201\SQLEXPRESS', '20261213';
