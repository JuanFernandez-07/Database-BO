-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN KIO (10.138.58.142), base sm_pos ███   — NO en Azure
-- 02 · SP_ObtenerVentaItemRanking: venta del día por producto (GNDITEM de la tienda)
--
-- Para qué: el Ranking (script 03, en Azure) reparte la venta de cada tienda entre Panadería,
-- Restaurante y Otros según los productos vendidos en el día. Este SP le da ese detalle: la venta del
-- día por ITEM, leída del GNDITEM de la propia tienda (sm_pos.dbo.GNDITEM, al momento), igual que la
-- propina de SP_ObtenerVentaRankingGT.
--
-- Devuelve: Item int, Monto decimal(18, 4) = SUM(DISCPRIC) del día. Trae todos los ítems, incluida la
-- propina de GT (999323): el filtro y la categoría se aplican en Azure. Los ítems con suma 0 no vienen.
-- Validado el 21/12/2026 con el día 20/12 (misma lectura, desde Azure):
--   134 (GT)    GNDITEM 156,140.35 (incluye propina 6,632.78)
--   503163 (SV) GNDITEM  14,388.06
--   1003 (USA)  GNDITEM  22,373.85
--
-- Qué NO cambia: los SP de venta (SP_ObtenerVentaRankingGT/SV/US) y nada de Azure. Es un SP nuevo.
--
-- Cómo correrlo:
--   1. Ventana NUEVA en KIO, base sm_pos. Ejecutar completo: corre en transacción y NO confirma solo.
--   2. Revisar el control: existe_sp = 1 y transaccion_abierta = 1.
--   3. En LA MISMA ventana: COMMIT TRANSACTION; enseguida.
--   4. Prueba (abajo, comentada): una tienda por país y la 155, midiendo el tiempo.
--   5. Prueba de cobertura (abajo, EN AZURE): todas las tiendas del job. Con el 03 activo, una tienda
--      sin venta por producto queda en ERROR y deja de actualizar su total: revisarla antes del 03.
-- Siguiente paso: 03 (Azure).
-- Volver atrás: DROP PROCEDURE dbo.SP_ObtenerVentaItemRanking;  (después de correr el 99 en Azure).
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_pos;
GO
SET XACT_ABORT ON;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
DECLARE @error NVARCHAR(400) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN DB_NAME() <> N'sm_pos'
            THEN N'La ventana no está en la base sm_pos de KIO'
        WHEN OBJECT_ID(N'dbo.SP_ObtenerVentaRankingGT', N'P') IS NULL
            THEN N'No existe dbo.SP_ObtenerVentaRankingGT: esta no es la base sm_pos de KIO'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

-- ─── SP ─────────────────────────────────────────────────────────────────────────────
-- Venta del día por ITEM desde el GNDITEM de la tienda. En algunas tiendas (115, 130) GNDITEM tiene
-- columnas nvarchar: se convierten igual que en SP_ObtenerVentaRankingGT.
CREATE OR ALTER PROCEDURE [dbo].[SP_ObtenerVentaItemRanking]
    @ip_tienda NVARCHAR(128),   -- ip\SQLEXPRESS de la tienda (tie_ip de aloha_tie_tienda)
    @fecha     CHAR(8)          -- YYYYMMDD
AS
BEGIN
    SET NOCOUNT ON;

    IF @fecha NOT LIKE '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
        THROW 50001, 'Fecha inválida: formato YYYYMMDD.', 1;

    DECLARE @sql NVARCHAR(MAX);
    DECLARE @sqlRemoto NVARCHAR(MAX);

    SET @sqlRemoto = N'
        SELECT TRY_CAST([ITEM] AS int)                    AS [Item],
               SUM(TRY_CAST([DISCPRIC] AS decimal(18, 4))) AS [Monto]
        FROM [sm_pos].[dbo].[GNDITEM] WITH (NOLOCK)
        WHERE [LC_DOB] = ''' + @fecha + N'''
        GROUP BY TRY_CAST([ITEM] AS int)
        HAVING SUM(TRY_CAST([DISCPRIC] AS decimal(18, 4))) <> 0';

    SET @sql = N'SELECT * FROM OPENQUERY(' + QUOTENAME(@ip_tienda) + N', ''' + REPLACE(@sqlRemoto, '''', '''''') + N''');';

    EXEC sp_executesql @sql;
END;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: existe_sp = 1 y transaccion_abierta = 1 → COMMIT TRANSACTION;
SELECT
    CASE WHEN OBJECT_ID(N'dbo.SP_ObtenerVentaItemRanking', N'P') IS NOT NULL THEN 1 ELSE 0 END AS existe_sp,
    @@TRANCOUNT AS transaccion_abierta;
GO

SET NOEXEC OFF;
GO

COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0

-- ─── Prueba, DESPUÉS del COMMIT (solo lectura) ─────────────────────────────────────
-- 1. En KIO: IP de las tiendas de prueba.
-- SELECT tie_codigo_aloha, tie_codigo_neg, LTRIM(RTRIM(tie_ip)) + N'\SQLEXPRESS' AS ip
-- FROM dbo.aloha_tie_tienda
-- WHERE tie_codigo_aloha IN ('134', '503163', '1003', '155');
--
-- 2. En KIO: la 155 (GNDITEM grande). Medir el tiempo: se suma a cada corrida del job (cada 15 min).
--    La propina de esa tienda tarda ~30 s; esto debería ser parecido.
-- EXEC dbo.SP_ObtenerVentaItemRanking N'192.168.180.201\SQLEXPRESS', '20261220';
--
-- 3. En AZURE (sm_backoffice), por el mismo camino que usará el job. Cambiar la IP por la del paso 1
--    (OPENQUERY solo acepta el texto fijo). El total debe dar lo de la cabecera:
--    134 → 156,140.35 · 503163 → 14,388.06 · 1003 → 22,373.85.
-- SELECT COUNT(*) AS items, SUM(Monto) AS total, SUM(CASE WHEN Item = 999323 THEN Monto END) AS propina
-- FROM OPENQUERY([10.138.58.142], 'EXEC [sm_pos].[dbo].[SP_ObtenerVentaItemRanking] ''<ip>\SQLEXPRESS'', ''20261220''
--     WITH RESULT SETS (([Item] int, [Monto] decimal(18, 4)))');

-- ─── Prueba de cobertura, EN AZURE (sm_backoffice), antes del 03 (solo lectura) ─────
-- Recorre las tiendas que importa el job (mismo filtro) y lee la venta por producto de hoy por el mismo
-- camino que usará el 03. No graba nada. Seleccionar el bloque de abajo (sin /* */) y ejecutarlo.
-- Revisar primero las filas con revisar = 1 (error de lectura o sin productos): con el 03 activo esas
-- tiendas quedarían en ERROR. "segundos" se suma a cada corrida del job.
/*
DECLARE @fecha CHAR(8) = CONVERT(CHAR(8), GETDATE(), 112);
DECLARE @tiendas TABLE (id INT IDENTITY(1, 1) PRIMARY KEY, tienda INT, ip NVARCHAR(128), codigo_neg INT);
DECLARE @resultado TABLE (tienda INT, codigo_neg INT, items INT, venta_sin_propina DECIMAL(18, 4),
                          segundos DECIMAL(10, 3), error NVARCHAR(2048));
DECLARE @i INT = 1, @max INT, @tienda INT, @ip NVARCHAR(128), @neg INT, @t0 DATETIME2;
DECLARE @sql NVARCHAR(MAX), @sqlKio NVARCHAR(MAX);

INSERT INTO @tiendas (tienda, ip, codigo_neg)
SELECT TRY_CONVERT(INT, t.tie_codigo_aloha), LTRIM(RTRIM(t.tie_ip)) + N'\SQLEXPRESS', t.tie_codigo_neg
FROM [10.138.58.142].[sm_pos].[dbo].[aloha_tie_tienda] t WITH (NOLOCK)
WHERE t.tie_ip IS NOT NULL AND LTRIM(RTRIM(t.tie_ip)) <> ''
  AND t.tie_estado = 1
  AND t.tie_importar_venta = 1
  AND t.tie_codigo_neg IN (1, 2, 3)
  AND TRY_CONVERT(INT, t.tie_codigo_aloha) IS NOT NULL;

DROP TABLE IF EXISTS #item;
CREATE TABLE #item (Item INT NULL, Monto DECIMAL(18, 4) NULL);
SET @max = (SELECT MAX(id) FROM @tiendas);

WHILE @i <= @max
BEGIN
    SELECT @tienda = tienda, @ip = ip, @neg = codigo_neg FROM @tiendas WHERE id = @i;
    SET @t0 = SYSDATETIME();
    TRUNCATE TABLE #item;
    BEGIN TRY
        SET @sqlKio = N'EXEC [sm_pos].[dbo].[SP_ObtenerVentaItemRanking] ''''' + @ip + N''''', ''''' + @fecha + N'''''
            WITH RESULT SETS (([Item] int, [Monto] decimal(18, 4)))';
        SET @sql = N'INSERT INTO #item SELECT * FROM OPENQUERY([10.138.58.142], ''' + @sqlKio + N''');';
        EXEC sp_executesql @sql;

        INSERT INTO @resultado (tienda, codigo_neg, items, venta_sin_propina, segundos, error)
        SELECT @tienda, @neg, COUNT(*), SUM(CASE WHEN Item = 999323 THEN 0 ELSE Monto END),
               DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0, NULL
        FROM #item;
    END TRY
    BEGIN CATCH
        INSERT INTO @resultado (tienda, codigo_neg, items, venta_sin_propina, segundos, error)
        VALUES (@tienda, @neg, 0, NULL, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0, ERROR_MESSAGE());
    END CATCH;
    SET @i += 1;
END;

SELECT CASE WHEN error IS NOT NULL OR ISNULL(venta_sin_propina, 0) <= 0 THEN 1 ELSE 0 END AS revisar,
       tienda, codigo_neg, items, venta_sin_propina, segundos, error
FROM @resultado
ORDER BY revisar DESC, segundos DESC;

SELECT COUNT(*) AS tiendas, SUM(CASE WHEN error IS NULL AND venta_sin_propina > 0 THEN 1 ELSE 0 END) AS con_productos,
       SUM(segundos) AS segundos_total
FROM @resultado;

DROP TABLE #item;
*/
