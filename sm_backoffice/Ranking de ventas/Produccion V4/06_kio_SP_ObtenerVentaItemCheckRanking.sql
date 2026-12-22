-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN KIO (10.138.58.142), base sm_pos ███   — NO en Azure
-- 06 · SP_ObtenerVentaItemCheckRanking: venta del día por CHECK y producto (GNDITEM de la tienda)
--
-- Para qué: el 07 (Azure) reparte cada factura entre Panadería, Restaurante y Otros con los productos de
-- SU check, así la categoría cuenta solo lo facturado hasta el momento, igual que el total (un check
-- abierto no tiene factura y no entra). Este SP le da ese detalle.
--
-- Devuelve: Check int, Item int, Monto decimal(18, 4) = SUM(DISCPRIC) del día por check e ítem. Trae
-- todos los ítems, incluida la propina de GT (999323): el filtro y la categoría se aplican en Azure.
-- Las filas con suma 0 no vienen. El cruce con la factura es GNDITEM.CHECK = Invoice.CheckNumber (el
-- mismo que ya usa la propina de SP_ObtenerVentaRankingGT).
-- Medido el 21/12/2026 con el día 20/12: 134 (GT) 1,253 de 1,253 facturas con productos en su check;
-- 503151 (SV) 1,210 de 1,210. En la 134 son 7,111 filas (check e ítem) contra 872 de SP_ObtenerVentaItemRanking.
--
-- Es un SP NUEVO: SP_ObtenerVentaItemRanking (02) sigue igual y lo sigue usando el job hasta el 07. Así
-- este script se puede correr en cualquier momento sin afectar al job. Después del 07, el 08 borra el del 02.
--
-- Cómo correrlo:
--   1. Ventana NUEVA en KIO, base sm_pos. Ejecutar completo: corre en transacción y NO confirma solo.
--   2. Revisar el control: existe_sp = 1 y transaccion_abierta = 1.
--   3. En LA MISMA ventana: COMMIT TRANSACTION; enseguida.
--   4. Prueba de cobertura y tiempo (abajo, EN AZURE): todas las tiendas del job.
-- Siguiente paso: 07 (Azure).
-- Volver atrás: DROP PROCEDURE dbo.SP_ObtenerVentaItemCheckRanking;  (solo si el 07 no está aplicado).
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
-- Venta del día por CHECK e ITEM desde el GNDITEM de la tienda. En algunas tiendas (115, 130) GNDITEM
-- tiene columnas nvarchar: se convierten igual que en SP_ObtenerVentaRankingGT.
CREATE OR ALTER PROCEDURE [dbo].[SP_ObtenerVentaItemCheckRanking]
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
        SELECT TRY_CAST([CHECK] AS int)                   AS [Check],
               TRY_CAST([ITEM] AS int)                    AS [Item],
               SUM(TRY_CAST([DISCPRIC] AS decimal(18, 4))) AS [Monto]
        FROM [sm_pos].[dbo].[GNDITEM] WITH (NOLOCK)
        WHERE [LC_DOB] = ''' + @fecha + N'''
        GROUP BY TRY_CAST([CHECK] AS int), TRY_CAST([ITEM] AS int)
        HAVING SUM(TRY_CAST([DISCPRIC] AS decimal(18, 4))) <> 0';

    SET @sql = N'SELECT * FROM OPENQUERY(' + QUOTENAME(@ip_tienda) + N', ''' + REPLACE(@sqlRemoto, '''', '''''') + N''');';

    EXEC sp_executesql @sql;
END;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: existe_sp = 1 y transaccion_abierta = 1 → COMMIT TRANSACTION;
SELECT
    CASE WHEN OBJECT_ID(N'dbo.SP_ObtenerVentaItemCheckRanking', N'P') IS NOT NULL THEN 1 ELSE 0 END AS existe_sp,
    @@TRANCOUNT AS transaccion_abierta;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0

-- ─── Prueba de cobertura y tiempo, EN AZURE (sm_backoffice), antes del 07 (solo lectura) ──
-- Recorre las tiendas que importa el job (mismo filtro) y lee la venta por check y producto de hoy por
-- el mismo camino que usará el 07. No graba nada. Seleccionar el bloque de abajo (sin /* */) y ejecutarlo.
-- Revisar: revisar = 1 (error de lectura o sin productos: con el 07 activo esa tienda quedaría en ERROR)
-- y "segundos": se suma a cada corrida del job (comparar con la prueba del 02: 112.689 s en total).
/*
DECLARE @fecha CHAR(8) = CONVERT(CHAR(8), GETDATE(), 112);
DECLARE @tiendas TABLE (id INT IDENTITY(1, 1) PRIMARY KEY, tienda INT, ip NVARCHAR(128), codigo_neg INT);
DECLARE @resultado TABLE (tienda INT, codigo_neg INT, filas INT, checks INT, venta_sin_propina DECIMAL(18, 4),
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

DROP TABLE IF EXISTS #item_check;
CREATE TABLE #item_check ([Check] INT NULL, Item INT NULL, Monto DECIMAL(18, 4) NULL);
SET @max = (SELECT MAX(id) FROM @tiendas);

WHILE @i <= @max
BEGIN
    SELECT @tienda = tienda, @ip = ip, @neg = codigo_neg FROM @tiendas WHERE id = @i;
    SET @t0 = SYSDATETIME();
    TRUNCATE TABLE #item_check;
    BEGIN TRY
        SET @sqlKio = N'EXEC [sm_pos].[dbo].[SP_ObtenerVentaItemCheckRanking] ''''' + @ip + N''''', ''''' + @fecha + N'''''
            WITH RESULT SETS (([Check] int, [Item] int, [Monto] decimal(18, 4)))';
        SET @sql = N'INSERT INTO #item_check SELECT * FROM OPENQUERY([10.138.58.142], ''' + @sqlKio + N''');';
        EXEC sp_executesql @sql;

        INSERT INTO @resultado (tienda, codigo_neg, filas, checks, venta_sin_propina, segundos, error)
        SELECT @tienda, @neg, COUNT(*), COUNT(DISTINCT [Check]), SUM(CASE WHEN Item = 999323 THEN 0 ELSE Monto END),
               DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0, NULL
        FROM #item_check;
    END TRY
    BEGIN CATCH
        INSERT INTO @resultado (tienda, codigo_neg, filas, checks, venta_sin_propina, segundos, error)
        VALUES (@tienda, @neg, 0, 0, NULL, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0, ERROR_MESSAGE());
    END CATCH;
    SET @i += 1;
END;

SELECT CASE WHEN error IS NOT NULL OR ISNULL(venta_sin_propina, 0) <= 0 THEN 1 ELSE 0 END AS revisar,
       tienda, codigo_neg, filas, checks, venta_sin_propina, segundos, error
FROM @resultado
ORDER BY revisar DESC, segundos DESC;

SELECT COUNT(*) AS tiendas, SUM(CASE WHEN error IS NULL AND venta_sin_propina > 0 THEN 1 ELSE 0 END) AS con_productos,
       SUM(filas) AS filas_total, SUM(segundos) AS segundos_total, MAX(segundos) AS tienda_mas_lenta
FROM @resultado;

DROP TABLE #item_check;
*/
