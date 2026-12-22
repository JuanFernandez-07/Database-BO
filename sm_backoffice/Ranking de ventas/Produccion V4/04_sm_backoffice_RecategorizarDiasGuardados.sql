-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE (Managed Instance), base sm_backoffice ███
-- 04 · Recategorizar por producto las fechas especiales ya guardadas (TY 2026 y LY 2025)
--
-- Por qué: el selector del Ranking muestra las fechas especiales activas (vta.rvt_fes_fecha_especial) y
-- compara TY (ese día de 2026) contra LY (el mismo día de 2025). Desde el 03 la venta nueva sale por
-- producto, pero lo ya guardado sigue por caja. Si se comparan así, la diferencia por categoría sale falsa
-- (ej. Restaurante +40% solo porque antes estaba subestimado). Este script reparte por producto esas
-- fechas SIN volver a importar nada y SIN cambiar totales. Los días que no son fecha especial no se tocan.
--
-- Cómo reparte (mismas reglas que el 03):
--   Mezcla por día y tienda = GNDITEM central ([ALOHA].[dbo].[GNDITEM]; completo para días pasados) +
--   catálogo del 01. Sin propina (999323); producto sin catálogo → otros.
--   El total de cada bloque (todas sus categorías) se reparte con esa mezcla: las categorías menores a
--   2 decimales y la mayor se queda el residuo; los conteos van completos a la mayor.
--   Se reparten TODOS los bloques del día: el LY de "hoy" se corta en el bloque de la hora de TY.
--   No cambian: el total por bloque, los bloques, rvd_actualizado_en ni rvd_ultimo_bloque.
--   Día-tienda sin GNDITEM central o sin negocio en vta.tie_tienda: queda como está (sale en el control).
--
-- Fechas (sección Parámetros, abajo): las fechas especiales activas de GT, SV y USA, en 2025 y 2026,
--   anteriores a hoy (hoy lo reparte el job). Una fecha especial de un solo negocio reparte todas las
--   tiendas de ese día: no afecta, el reparto por producto vale para cualquier día.
--   Correrlo a partir del 22/12/2026: así entra también el 21/12, grabado por caja hasta el COMMIT del 03.
--
-- Respaldo: la primera vez que se recategoriza un día-tienda, sus filas originales (por caja) se copian a
-- vta.rvt_rcc_respaldo_categoria_caja. Volver a correr el script no pisa ese respaldo. El 99 lo restaura.
--
-- Cómo correrlo:
--   0. Antes: 01 y 03 confirmados.
--   1. Ventana NUEVA en sm_backoffice.
--   2. Para revisar sin aplicar: seleccionar desde el inicio hasta el FIN DE LA PARTE A y ejecutar. La
--      Parte A solo usa tablas temporales y no bloquea nada (tarda lo que tarde el GNDITEM central).
--      Revisar: bloques_que_no_cuadran = 0, cobertura por fecha y tiendas a revisar (ej. 120 del 31/12/2025).
--   3. Aplicar: ejecutar el script COMPLETO con poca venta (después del cierre de tiendas o antes de abrir).
--      La Parte B abre la transacción y toma el bloqueo del resumen, el mismo del job: mientras esté
--      abierta, el job y la pantalla ESPERAN.
--   4. Control final: bloques_que_no_cuadran = 0, dias_sin_respaldo = 0, transaccion_abierta = 1.
--      En LA MISMA ventana: COMMIT TRANSACTION; ENSEGUIDA.
-- Volver atrás: 99.
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_backoffice;
GO
SET XACT_ABORT ON;
GO

-- ─── Parámetros: fechas a recategorizar ─────────────────────────────────────────────
-- Fechas especiales activas del Ranking (las del selector) en los años guardados por caja:
-- 2025 (LY) y 2026 (TY). Solo días anteriores a hoy: hoy lo reparte el job.
DECLARE @anios TABLE (anio INT NOT NULL PRIMARY KEY);
INSERT INTO @anios (anio) VALUES (2025), (2026);

DROP TABLE IF EXISTS #rcp_fechas;
CREATE TABLE #rcp_fechas (fecha DATE NOT NULL PRIMARY KEY);

INSERT INTO #rcp_fechas (fecha)
SELECT DISTINCT d.fecha
FROM vta.rvt_fes_fecha_especial f
CROSS JOIN @anios a
CROSS APPLY (SELECT TRY_CONVERT(DATE, CONCAT(a.anio, RIGHT(CONCAT('0', f.fes_mes), 2),
                                             RIGHT(CONCAT('0', f.fes_dia), 2)), 112) AS fecha) d
WHERE f.fes_estado = 1
  AND f.fes_codigo_neg IN (1, 2, 3)
  AND d.fecha < CAST(GETDATE() AS DATE);   -- una fecha inválida (ej. 29/02) sale NULL y no entra
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
DECLARE @productos_catalogo BIGINT =
    (SELECT SUM(p.rows) FROM sys.partitions p
     WHERE p.object_id = OBJECT_ID(N'vta.rvt_pca_producto_categoria') AND p.index_id IN (0, 1));

DECLARE @error NVARCHAR(400) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN DB_NAME() <> N'sm_backoffice'
            THEN N'La ventana no está en la base sm_backoffice'
        WHEN ISNULL(@productos_catalogo, 0) = 0
            THEN N'El catálogo vta.rvt_pca_producto_categoria no existe o está vacío: correr y confirmar el 01'
        WHEN OBJECT_ID(N'vta.rvt_mcp_mezcla_categoria_producto', N'U') IS NULL
            THEN N'No existe vta.rvt_mcp_mezcla_categoria_producto: correr y confirmar el 03'
        WHEN NOT EXISTS (SELECT 1 FROM #rcp_fechas)
            THEN N'No hay fechas especiales activas anteriores a hoy: revisar vta.rvt_fes_fecha_especial'
        WHEN EXISTS (SELECT 1 FROM #rcp_fechas WHERE fecha >= CAST(GETDATE() AS DATE))
            THEN N'El rango incluye hoy o fechas futuras: esos días los reparte el job'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

-- ═══ PARTE A · Cálculo (solo tablas temporales: no bloquea el resumen) ══════════════
DROP TABLE IF EXISTS #rcp_tienda, #rcp_origen, #rcp_dia, #rcp_item, #rcp_mezcla, #rcp_cobertura, #rcp_nuevo;

-- Negocio de cada tienda (el catálogo es por negocio). Misma tabla de tiendas que la pantalla.
SELECT TRY_CONVERT(INT, t.tie_codigo) AS tienda, MIN(t.tie_codigo_neg) AS codigo_neg
INTO #rcp_tienda
FROM vta.tie_tienda t
WHERE t.tie_codigo_neg IN (1, 2, 3)
  AND TRY_CONVERT(INT, t.tie_codigo) IS NOT NULL
GROUP BY TRY_CONVERT(INT, t.tie_codigo)
HAVING COUNT(DISTINCT t.tie_codigo_neg) = 1;

-- Foto de lo guardado en las fechas (todas las filas: todos los bloques y categorías).
SELECT r.rvd_fecha AS fecha, r.rvd_codigo_tie AS tienda, r.rvd_bloque AS bloque, r.rvd_categoria AS categoria,
       r.rvd_venta_sin_iva AS venta_sin_iva, r.rvd_iva AS iva, r.rvd_venta_con_iva AS venta_con_iva,
       r.rvd_reembolso_sin_iva AS reembolso_sin_iva, r.rvd_cantidad_ventas AS cantidad_ventas,
       r.rvd_cantidad_reembolsos AS cantidad_reembolsos, r.rvd_actualizado_en AS actualizado_en,
       r.rvd_propina AS propina, r.rvd_ultimo_bloque AS ultimo_bloque
INTO #rcp_origen
FROM vta.rvt_rvd_resumen_venta_diaria r
JOIN #rcp_fechas f ON f.fecha = r.rvd_fecha;

-- Día-tienda con venta guardada y su total del día (último bloque, sin propina).
SELECT o.fecha, o.tienda, t.codigo_neg,
       SUM(CASE WHEN o.ultimo_bloque = 1 THEN o.venta_con_iva ELSE 0 END) AS venta_ranking
INTO #rcp_dia
FROM #rcp_origen o
LEFT JOIN #rcp_tienda t ON t.tienda = o.tienda
GROUP BY o.fecha, o.tienda, t.codigo_neg;

-- Venta por producto del GNDITEM central, por día, tienda e ítem (misma lectura que la validación del 21/12).
-- Solo los días con venta guardada: una fecha especial sin datos en el Ranking no se lee.
SELECT CAST(g.LC_DOB AS DATE)                    AS fecha,
       TRY_CAST(g.LC_UNIT AS INT)                AS tienda,
       TRY_CAST(g.ITEM AS INT)                   AS item,
       SUM(TRY_CAST(g.DISCPRIC AS DECIMAL(18, 4))) AS monto
INTO #rcp_item
FROM (SELECT DISTINCT fecha FROM #rcp_dia) f
JOIN [ALOHA].[dbo].[GNDITEM] g ON g.LC_DOB = f.fecha
GROUP BY CAST(g.LC_DOB AS DATE), TRY_CAST(g.LC_UNIT AS INT), TRY_CAST(g.ITEM AS INT);

-- Mezcla por día y tienda (mismas reglas que vta.rvd_CategorizarPorProducto).
WITH por_categoria AS (
    SELECT d.fecha, d.tienda, c.categoria,
           SUM(i.monto) AS monto,
           SUM(CASE WHEN p.pca_codigo_item IS NULL THEN i.monto ELSE 0 END) AS monto_sin_catalogo
    FROM #rcp_dia d
    JOIN #rcp_item i ON i.fecha = d.fecha AND i.tienda = d.tienda
    LEFT JOIN vta.rvt_pca_producto_categoria p
           ON p.pca_codigo_neg  = d.codigo_neg
          AND p.pca_codigo_item = i.item
    CROSS APPLY (SELECT ISNULL(p.pca_categoria, 'otros') AS categoria) c
    WHERE d.codigo_neg IS NOT NULL
      AND i.monto IS NOT NULL
      AND (i.item IS NULL OR i.item <> 999323)  -- propina (GT)
    GROUP BY d.fecha, d.tienda, c.categoria
    HAVING SUM(i.monto) > 0
)
SELECT fecha, tienda, categoria,
       CAST(monto AS DECIMAL(18, 4))              AS monto,
       CAST(monto_sin_catalogo AS DECIMAL(18, 4)) AS monto_sin_catalogo,
       CAST(CAST(monto AS DECIMAL(18, 4))
            / CAST(SUM(monto) OVER (PARTITION BY fecha, tienda) AS DECIMAL(18, 4)) AS DECIMAL(20, 18)) AS proporcion,
       CASE WHEN ROW_NUMBER() OVER (PARTITION BY fecha, tienda ORDER BY monto DESC, categoria) = 1
            THEN 1 ELSE 0 END AS es_mayor
INTO #rcp_mezcla
FROM por_categoria;

-- Cobertura: qué día-tienda se recategoriza y cuánto cubre el GNDITEM central de lo guardado.
SELECT d.fecha, d.tienda, d.codigo_neg, d.venta_ranking, g.monto_gnditem,
       CAST(g.monto_gnditem / NULLIF(d.venta_ranking, 0) AS DECIMAL(9, 4)) AS factor,
       CASE WHEN d.codigo_neg IS NULL THEN 'sin negocio'
            WHEN m.hay_mezcla IS NULL THEN 'sin GNDITEM'
            ELSE 'recategorizar'
       END AS estado
INTO #rcp_cobertura
FROM #rcp_dia d
OUTER APPLY (SELECT SUM(i.monto) AS monto_gnditem
             FROM #rcp_item i
             WHERE i.fecha = d.fecha AND i.tienda = d.tienda
               AND (i.item IS NULL OR i.item <> 999323)) g
OUTER APPLY (SELECT TOP (1) 1 AS hay_mezcla
             FROM #rcp_mezcla mz
             WHERE mz.fecha = d.fecha AND mz.tienda = d.tienda) m;

-- Filas nuevas: el total de cada bloque repartido con la mezcla del día.
WITH bloque AS (
    SELECT o.fecha, o.tienda, o.bloque,
           SUM(o.venta_sin_iva)       AS venta_sin_iva,
           SUM(o.iva)                 AS iva,
           SUM(o.venta_con_iva)       AS venta_con_iva,
           SUM(o.reembolso_sin_iva)   AS reembolso_sin_iva,
           SUM(o.propina)             AS propina,
           SUM(o.cantidad_ventas)     AS cantidad_ventas,
           SUM(o.cantidad_reembolsos) AS cantidad_reembolsos,
           MAX(o.actualizado_en)      AS actualizado_en,
           MAX(CAST(o.ultimo_bloque AS INT)) AS ultimo_bloque
    FROM #rcp_origen o
    WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
                  WHERE c.fecha = o.fecha AND c.tienda = o.tienda AND c.estado = 'recategorizar')
    GROUP BY o.fecha, o.tienda, o.bloque
),
parte AS (
    SELECT b.fecha, b.tienda, b.bloque, m.categoria, m.es_mayor,
           b.venta_sin_iva, b.iva, b.venta_con_iva, b.reembolso_sin_iva, b.propina,
           b.cantidad_ventas, b.cantidad_reembolsos, b.actualizado_en, b.ultimo_bloque,
           ROUND(b.venta_sin_iva     * m.proporcion, 2) AS r_venta_sin_iva,
           ROUND(b.iva               * m.proporcion, 2) AS r_iva,
           ROUND(b.venta_con_iva     * m.proporcion, 2) AS r_venta_con_iva,
           ROUND(b.reembolso_sin_iva * m.proporcion, 2) AS r_reembolso_sin_iva,
           ROUND(b.propina           * m.proporcion, 2) AS r_propina
    FROM bloque b
    JOIN #rcp_mezcla m ON m.fecha = b.fecha AND m.tienda = b.tienda
),
menores AS (
    -- Lo que se llevan las categorías menores de cada bloque.
    SELECT p.*,
           SUM(CASE WHEN p.es_mayor = 0 THEN p.r_venta_sin_iva     ELSE 0 END) OVER (PARTITION BY p.fecha, p.tienda, p.bloque) AS m_venta_sin_iva,
           SUM(CASE WHEN p.es_mayor = 0 THEN p.r_iva               ELSE 0 END) OVER (PARTITION BY p.fecha, p.tienda, p.bloque) AS m_iva,
           SUM(CASE WHEN p.es_mayor = 0 THEN p.r_venta_con_iva     ELSE 0 END) OVER (PARTITION BY p.fecha, p.tienda, p.bloque) AS m_venta_con_iva,
           SUM(CASE WHEN p.es_mayor = 0 THEN p.r_reembolso_sin_iva ELSE 0 END) OVER (PARTITION BY p.fecha, p.tienda, p.bloque) AS m_reembolso_sin_iva,
           SUM(CASE WHEN p.es_mayor = 0 THEN p.r_propina           ELSE 0 END) OVER (PARTITION BY p.fecha, p.tienda, p.bloque) AS m_propina
    FROM parte p
)
SELECT fecha, tienda, bloque, categoria,
       CAST(CASE WHEN es_mayor = 1 THEN venta_sin_iva     - m_venta_sin_iva     ELSE r_venta_sin_iva     END AS DECIMAL(18, 2)) AS venta_sin_iva,
       CAST(CASE WHEN es_mayor = 1 THEN iva               - m_iva               ELSE r_iva               END AS DECIMAL(18, 2)) AS iva,
       CAST(CASE WHEN es_mayor = 1 THEN venta_con_iva     - m_venta_con_iva     ELSE r_venta_con_iva     END AS DECIMAL(18, 2)) AS venta_con_iva,
       CAST(CASE WHEN es_mayor = 1 THEN reembolso_sin_iva - m_reembolso_sin_iva ELSE r_reembolso_sin_iva END AS DECIMAL(18, 2)) AS reembolso_sin_iva,
       CASE WHEN es_mayor = 1 THEN cantidad_ventas     ELSE 0 END AS cantidad_ventas,
       CASE WHEN es_mayor = 1 THEN cantidad_reembolsos ELSE 0 END AS cantidad_reembolsos,
       actualizado_en,
       CAST(CASE WHEN es_mayor = 1 THEN propina - m_propina ELSE r_propina END AS DECIMAL(18, 2)) AS propina,
       CAST(ultimo_bloque AS BIT) AS ultimo_bloque
INTO #rcp_nuevo
FROM menores;

-- ─── Control de la Parte A ──────────────────────────────────────────────────────────
-- 1. Totales por bloque antes contra después. Esperado: bloques_que_no_cuadran = 0.
WITH antes AS (
    SELECT o.fecha, o.tienda, o.bloque,
           SUM(o.venta_sin_iva) AS venta_sin_iva, SUM(o.iva) AS iva, SUM(o.venta_con_iva) AS venta_con_iva,
           SUM(o.reembolso_sin_iva) AS reembolso_sin_iva, SUM(o.propina) AS propina,
           SUM(o.cantidad_ventas) AS cantidad_ventas, SUM(o.cantidad_reembolsos) AS cantidad_reembolsos
    FROM #rcp_origen o
    WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
                  WHERE c.fecha = o.fecha AND c.tienda = o.tienda AND c.estado = 'recategorizar')
    GROUP BY o.fecha, o.tienda, o.bloque
),
despues AS (
    SELECT n.fecha, n.tienda, n.bloque,
           SUM(n.venta_sin_iva) AS venta_sin_iva, SUM(n.iva) AS iva, SUM(n.venta_con_iva) AS venta_con_iva,
           SUM(n.reembolso_sin_iva) AS reembolso_sin_iva, SUM(n.propina) AS propina,
           SUM(n.cantidad_ventas) AS cantidad_ventas, SUM(n.cantidad_reembolsos) AS cantidad_reembolsos
    FROM #rcp_nuevo n
    GROUP BY n.fecha, n.tienda, n.bloque
),
diferencias AS (
    SELECT COUNT(*) AS bloques
    FROM antes a
    FULL JOIN despues d ON d.fecha = a.fecha AND d.tienda = a.tienda AND d.bloque = a.bloque
    WHERE a.fecha IS NULL OR d.fecha IS NULL
       OR a.venta_sin_iva <> d.venta_sin_iva OR a.iva <> d.iva OR a.venta_con_iva <> d.venta_con_iva
       OR a.reembolso_sin_iva <> d.reembolso_sin_iva OR a.propina <> d.propina
       OR a.cantidad_ventas <> d.cantidad_ventas OR a.cantidad_reembolsos <> d.cantidad_reembolsos
)
SELECT (SELECT COUNT(*) FROM #rcp_cobertura WHERE estado = 'recategorizar') AS dias_tienda_a_recategorizar,
       (SELECT COUNT(*) FROM #rcp_nuevo) AS filas_nuevas,
       d.bloques AS bloques_que_no_cuadran
FROM diferencias d;

-- 2. Cobertura por fecha. factor = GNDITEM central / venta guardada del día (≈ 1; SV 2025 ≈ 1.13 porque
--    ese año rvd_venta_con_iva quedó sin IVA). 'sin GNDITEM' y 'sin negocio' quedan por caja.
SELECT fecha, estado, COUNT(*) AS tiendas,
       SUM(venta_ranking) AS venta_ranking, SUM(monto_gnditem) AS monto_gnditem,
       SUM(CASE WHEN estado = 'recategorizar'
                 AND factor NOT BETWEEN 0.98 AND 1.02
                 AND NOT (codigo_neg = 2 AND factor BETWEEN 1.11 AND 1.15)
                THEN 1 ELSE 0 END) AS tiendas_a_revisar
FROM #rcp_cobertura
GROUP BY fecha, estado
ORDER BY fecha, estado;

-- 3. Día-tienda a revisar: sin GNDITEM, sin negocio o con un GNDITEM que no cubre lo guardado.
--    Con factor alto (ej. 120 del 31/12/2025, LY incompleto) la mezcla sigue siendo válida: se recategoriza.
SELECT fecha, tienda, codigo_neg, estado, venta_ranking, monto_gnditem, factor
FROM #rcp_cobertura
WHERE estado <> 'recategorizar'
   OR factor IS NULL
   OR (factor NOT BETWEEN 0.98 AND 1.02 AND NOT (codigo_neg = 2 AND factor BETWEEN 1.11 AND 1.15))
ORDER BY fecha, tienda;

-- 4. Venta del día por categoría (último bloque, sin IVA): por caja contra por producto.
WITH caja AS (
    SELECT o.fecha, o.categoria, SUM(o.venta_sin_iva) AS venta
    FROM #rcp_origen o
    WHERE o.ultimo_bloque = 1
      AND EXISTS (SELECT 1 FROM #rcp_cobertura c
                  WHERE c.fecha = o.fecha AND c.tienda = o.tienda AND c.estado = 'recategorizar')
    GROUP BY o.fecha, o.categoria
),
producto AS (
    SELECT n.fecha, n.categoria, SUM(n.venta_sin_iva) AS venta
    FROM #rcp_nuevo n
    WHERE n.ultimo_bloque = 1
    GROUP BY n.fecha, n.categoria
)
SELECT COALESCE(c.fecha, p.fecha) AS fecha,
       COALESCE(c.categoria, p.categoria) AS categoria,
       ISNULL(c.venta, 0) AS venta_por_caja,
       ISNULL(p.venta, 0) AS venta_por_producto,
       CAST(100.0 * ISNULL(c.venta, 0) / NULLIF(SUM(ISNULL(c.venta, 0)) OVER (PARTITION BY COALESCE(c.fecha, p.fecha)), 0) AS DECIMAL(9, 1)) AS pct_caja,
       CAST(100.0 * ISNULL(p.venta, 0) / NULLIF(SUM(ISNULL(p.venta, 0)) OVER (PARTITION BY COALESCE(c.fecha, p.fecha)), 0) AS DECIMAL(9, 1)) AS pct_producto
FROM caja c
FULL JOIN producto p ON p.fecha = c.fecha AND p.categoria = c.categoria
ORDER BY 1, 2;
GO
-- ═══ FIN DE LA PARTE A ══════════════════════════════════════════════════════════════

-- ═══ PARTE B · Aplicar (transacción: el job y la pantalla esperan hasta el COMMIT) ═══
-- Las filas de #rcp_nuevo se cuentan por el catálogo de tempdb: si la Parte A falló, la tabla no existe.
DECLARE @filas_nuevas BIGINT =
    (SELECT SUM(p.rows) FROM tempdb.sys.partitions p
     WHERE p.object_id = OBJECT_ID(N'tempdb..#rcp_nuevo') AND p.index_id IN (0, 1));

IF @@TRANCOUNT > 0 OR ISNULL(@filas_nuevas, 0) = 0
BEGIN
    RAISERROR(N'La Parte A no terminó, no hay nada que recategorizar o hay una transacción abierta. No se aplicó nada.', 16, 1);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

-- Respaldo de las filas por caja (la primera vez que se recategoriza cada día-tienda).
IF OBJECT_ID(N'vta.rvt_rcc_respaldo_categoria_caja', N'U') IS NULL
    CREATE TABLE vta.rvt_rcc_respaldo_categoria_caja (
        rcc_fecha               DATE           NOT NULL,
        rcc_codigo_tie          INT            NOT NULL,
        rcc_bloque              DATETIME2(0)   NOT NULL,
        rcc_categoria           VARCHAR(20)    NOT NULL,
        rcc_venta_sin_iva       DECIMAL(18, 2) NOT NULL,
        rcc_iva                 DECIMAL(18, 2) NOT NULL,
        rcc_venta_con_iva       DECIMAL(18, 2) NOT NULL,
        rcc_reembolso_sin_iva   DECIMAL(18, 2) NOT NULL,
        rcc_cantidad_ventas     INT            NOT NULL,
        rcc_cantidad_reembolsos INT            NOT NULL,
        rcc_actualizado_en      DATETIME2(0)   NOT NULL,
        rcc_propina             DECIMAL(18, 2) NOT NULL,
        rcc_ultimo_bloque       BIT            NOT NULL,
        rcc_respaldado_en       DATETIME2(0)   NOT NULL,  -- cuándo lo copió el 04
        CONSTRAINT PK_rvt_rcc_respaldo_categoria_caja
            PRIMARY KEY (rcc_fecha, rcc_codigo_tie, rcc_bloque, rcc_categoria)
    );
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se aplica nada.', 16, 1);
    SET NOEXEC ON;
END;
GO

DECLARE @lock INT, @ahora DATETIME2(0) = SYSDATETIME();

-- Mismo bloqueo que vta.rvd_GuardarDocumentos: el job no graba mientras esto esté abierto.
EXEC @lock = sp_getapplock
    @Resource = N'vta.rvt_rvd_resumen_venta_diaria', @LockMode = N'Exclusive',
    @LockOwner = N'Transaction', @LockTimeout = 60000;
IF @lock < 0
    THROW 50002, N'No se obtuvo el bloqueo del resumen de venta diaria (el job lo tiene): volver a correr. No se aplicó nada.', 1;

-- Nada cambió desde la Parte A (un reintento del job pudo regrabar un día de este año).
IF EXISTS (
    SELECT 1
    FROM #rcp_cobertura c
    CROSS APPLY (SELECT COUNT(*) AS filas, SUM(r.rvd_venta_sin_iva) AS venta, MAX(r.rvd_actualizado_en) AS actualizado
                 FROM vta.rvt_rvd_resumen_venta_diaria r
                 WHERE r.rvd_fecha = c.fecha AND r.rvd_codigo_tie = c.tienda) a
    CROSS APPLY (SELECT COUNT(*) AS filas, SUM(o.venta_sin_iva) AS venta, MAX(o.actualizado_en) AS actualizado
                 FROM #rcp_origen o
                 WHERE o.fecha = c.fecha AND o.tienda = c.tienda) b
    WHERE c.estado = 'recategorizar'
      AND (a.filas <> b.filas OR a.venta <> b.venta OR a.actualizado <> b.actualizado)
)
    THROW 50003, N'Algún día cambió desde la Parte A: no se aplicó nada. Volver a correr el script completo.', 1;

-- Totales por bloque iguales (la misma revisión de la Parte A, por si se saltó).
IF EXISTS (
    SELECT 1
    FROM (SELECT o.fecha, o.tienda, o.bloque, SUM(o.venta_sin_iva) AS venta_sin_iva, SUM(o.propina) AS propina,
                 SUM(o.cantidad_ventas) AS cantidad_ventas
          FROM #rcp_origen o
          WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
                        WHERE c.fecha = o.fecha AND c.tienda = o.tienda AND c.estado = 'recategorizar')
          GROUP BY o.fecha, o.tienda, o.bloque) a
    FULL JOIN (SELECT n.fecha, n.tienda, n.bloque, SUM(n.venta_sin_iva) AS venta_sin_iva, SUM(n.propina) AS propina,
                      SUM(n.cantidad_ventas) AS cantidad_ventas
               FROM #rcp_nuevo n
               GROUP BY n.fecha, n.tienda, n.bloque) d
           ON d.fecha = a.fecha AND d.tienda = a.tienda AND d.bloque = a.bloque
    WHERE a.fecha IS NULL OR d.fecha IS NULL
       OR a.venta_sin_iva <> d.venta_sin_iva OR a.propina <> d.propina OR a.cantidad_ventas <> d.cantidad_ventas
)
    THROW 50004, N'El reparto no conserva los totales por bloque: no se aplicó nada.', 1;

-- 1. Respaldo por caja (no pisa un respaldo anterior del mismo día-tienda).
INSERT INTO vta.rvt_rcc_respaldo_categoria_caja (
    rcc_fecha, rcc_codigo_tie, rcc_bloque, rcc_categoria,
    rcc_venta_sin_iva, rcc_iva, rcc_venta_con_iva, rcc_reembolso_sin_iva,
    rcc_cantidad_ventas, rcc_cantidad_reembolsos, rcc_actualizado_en, rcc_propina,
    rcc_ultimo_bloque, rcc_respaldado_en)
SELECT o.fecha, o.tienda, o.bloque, o.categoria,
       o.venta_sin_iva, o.iva, o.venta_con_iva, o.reembolso_sin_iva,
       o.cantidad_ventas, o.cantidad_reembolsos, o.actualizado_en, o.propina,
       o.ultimo_bloque, @ahora
FROM #rcp_origen o
WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
              WHERE c.fecha = o.fecha AND c.tienda = o.tienda AND c.estado = 'recategorizar')
  AND NOT EXISTS (SELECT 1 FROM vta.rvt_rcc_respaldo_categoria_caja rc
                  WHERE rc.rcc_fecha = o.fecha AND rc.rcc_codigo_tie = o.tienda);

-- 2. Mezcla de cada día-tienda (origen aloha).
DELETE m
FROM vta.rvt_mcp_mezcla_categoria_producto m
WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
              WHERE c.fecha = m.mcp_fecha AND c.tienda = m.mcp_codigo_tie AND c.estado = 'recategorizar');

INSERT INTO vta.rvt_mcp_mezcla_categoria_producto (
    mcp_fecha, mcp_codigo_tie, mcp_categoria, mcp_monto, mcp_monto_sin_catalogo,
    mcp_proporcion, mcp_origen, mcp_actualizado_en)
SELECT mz.fecha, mz.tienda, mz.categoria, mz.monto, mz.monto_sin_catalogo,
       mz.proporcion, 'aloha', @ahora
FROM #rcp_mezcla mz
WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
              WHERE c.fecha = mz.fecha AND c.tienda = mz.tienda AND c.estado = 'recategorizar');

-- 3. Reemplazar las filas del día-tienda por las repartidas por producto.
DELETE r
FROM vta.rvt_rvd_resumen_venta_diaria r
WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
              WHERE c.fecha = r.rvd_fecha AND c.tienda = r.rvd_codigo_tie AND c.estado = 'recategorizar');

INSERT INTO vta.rvt_rvd_resumen_venta_diaria (
    rvd_fecha, rvd_codigo_tie, rvd_categoria,
    rvd_venta_sin_iva, rvd_iva, rvd_venta_con_iva, rvd_reembolso_sin_iva,
    rvd_cantidad_ventas, rvd_cantidad_reembolsos, rvd_actualizado_en, rvd_propina,
    rvd_bloque, rvd_ultimo_bloque)
SELECT n.fecha, n.tienda, n.categoria,
       n.venta_sin_iva, n.iva, n.venta_con_iva, n.reembolso_sin_iva,
       n.cantidad_ventas, n.cantidad_reembolsos, n.actualizado_en, n.propina,
       n.bloque, n.ultimo_bloque
FROM #rcp_nuevo n;
GO

-- ─── Control final ──────────────────────────────────────────────────────────────────
-- Esperado: bloques_que_no_cuadran = 0, dias_sin_respaldo = 0, transaccion_abierta = 1
--           → COMMIT TRANSACTION; ENSEGUIDA (el job y la pantalla esperan).
WITH antes AS (
    SELECT o.fecha, o.tienda, o.bloque,
           SUM(o.venta_sin_iva) AS venta_sin_iva, SUM(o.iva) AS iva, SUM(o.venta_con_iva) AS venta_con_iva,
           SUM(o.reembolso_sin_iva) AS reembolso_sin_iva, SUM(o.propina) AS propina,
           SUM(o.cantidad_ventas) AS cantidad_ventas, SUM(o.cantidad_reembolsos) AS cantidad_reembolsos,
           MAX(CAST(o.ultimo_bloque AS INT)) AS ultimo_bloque
    FROM #rcp_origen o
    WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
                  WHERE c.fecha = o.fecha AND c.tienda = o.tienda AND c.estado = 'recategorizar')
    GROUP BY o.fecha, o.tienda, o.bloque
),
ahora AS (
    SELECT r.rvd_fecha AS fecha, r.rvd_codigo_tie AS tienda, r.rvd_bloque AS bloque,
           SUM(r.rvd_venta_sin_iva) AS venta_sin_iva, SUM(r.rvd_iva) AS iva, SUM(r.rvd_venta_con_iva) AS venta_con_iva,
           SUM(r.rvd_reembolso_sin_iva) AS reembolso_sin_iva, SUM(r.rvd_propina) AS propina,
           SUM(r.rvd_cantidad_ventas) AS cantidad_ventas, SUM(r.rvd_cantidad_reembolsos) AS cantidad_reembolsos,
           MAX(CAST(r.rvd_ultimo_bloque AS INT)) AS ultimo_bloque
    FROM vta.rvt_rvd_resumen_venta_diaria r
    WHERE EXISTS (SELECT 1 FROM #rcp_cobertura c
                  WHERE c.fecha = r.rvd_fecha AND c.tienda = r.rvd_codigo_tie AND c.estado = 'recategorizar')
    GROUP BY r.rvd_fecha, r.rvd_codigo_tie, r.rvd_bloque
),
diferencias AS (
    SELECT COUNT(*) AS bloques
    FROM antes a
    FULL JOIN ahora h ON h.fecha = a.fecha AND h.tienda = a.tienda AND h.bloque = a.bloque
    WHERE a.fecha IS NULL OR h.fecha IS NULL
       OR a.venta_sin_iva <> h.venta_sin_iva OR a.iva <> h.iva OR a.venta_con_iva <> h.venta_con_iva
       OR a.reembolso_sin_iva <> h.reembolso_sin_iva OR a.propina <> h.propina
       OR a.cantidad_ventas <> h.cantidad_ventas OR a.cantidad_reembolsos <> h.cantidad_reembolsos
       OR a.ultimo_bloque <> h.ultimo_bloque
)
SELECT (SELECT COUNT(*) FROM #rcp_cobertura WHERE estado = 'recategorizar') AS dias_tienda_recategorizados,
       (SELECT COUNT(*)
        FROM #rcp_cobertura c
        WHERE c.estado = 'recategorizar'
          AND NOT EXISTS (SELECT 1 FROM vta.rvt_rcc_respaldo_categoria_caja rc
                          WHERE rc.rcc_fecha = c.fecha AND rc.rcc_codigo_tie = c.tienda)) AS dias_sin_respaldo,
       d.bloques AS bloques_que_no_cuadran,
       @@TRANCOUNT AS transaccion_abierta
FROM diferencias d;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0
