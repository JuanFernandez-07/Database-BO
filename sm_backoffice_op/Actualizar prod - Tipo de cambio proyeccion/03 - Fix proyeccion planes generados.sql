-- =============================================
-- 03 - Fix de la proyección en planes YA generados (negocios USD: SMSV, SMUS)
--
-- Recalcula pld_proyectado_vender con la venta proyectada convertida a USD (/ 7.8)
-- y escala en la misma proporción la proyección de cada horneada estándar.
-- Alcance: planes desde HOY (hora Guatemala) en adelante, que NO estén CERRADOS (estado 2).
-- NO toca: cantidad a hornear, pedido chef, horneadas extraordinarias, ni Guatemala.
--
-- Idempotente: recalcula desde PDS y factor SKU; si se corre dos veces, la segunda
-- no encuentra diferencias y no modifica nada.
-- Corre en transacción y NO confirma solo: revisar los controles y ejecutar COMMIT
-- en la MISMA ventana. Correr DESPUÉS del 02.
-- =============================================

USE [sm_backoffice_op];
GO

SET XACT_ABORT ON;
BEGIN TRANSACTION;

DECLARE @TasaCambioGtqUsd DECIMAL(18,4) = 7.8;
DECLARE @FechaDesde       DATE = CAST(SYSDATETIMEOFFSET() AT TIME ZONE 'Central America Standard Time' AS DATE);

IF OBJECT_ID('tempdb..#Ajuste') IS NOT NULL DROP TABLE #Ajuste;

-- ─── 1. Proyección correcta por producto (misma fórmula del SP, con venta en USD) ───
SELECT
    d.pld_codigo_neg,
    d.pld_tienda_codigo,
    d.pld_fecha,
    d.pld_pro_codigo,
    d.pld_proyectado_vender AS proyectado_anterior,
    CASE
        WHEN vp.venta_gtq > 0 AND f.fct_factor_sku > 0
        THEN CAST(CAST(vp.venta_gtq / @TasaCambioGtqUsd AS DECIMAL(18,4))
                  * f.fct_factor_sku / 1000.0 AS DECIMAL(18,4))
        ELSE 0
    END AS proyectado_nuevo
INTO #Ajuste
FROM plh.plh_pla_planes p
INNER JOIN plh.Vw_plh_neg_Negocios n
        ON CAST(n.neg_codigo AS NVARCHAR(20)) = p.pla_codigo_neg
       AND n.neg_moneda = 'USD'
INNER JOIN plh.plh_pld_plan_detalle d
        ON d.pld_codigo_neg    = p.pla_codigo_neg
       AND d.pld_tienda_codigo = p.pla_tienda_codigo
       AND d.pld_fecha         = p.pla_fecha
OUTER APPLY (
    SELECT MAX(v.venta_proyectada) AS venta_gtq
    FROM plh.Vw_Vista_Venta_proyectada v
    WHERE v.negocio = n.neg_alias
      AND v.tienda  = p.pla_tienda_codigo
      AND v.fecha   = p.pla_fecha
) vp
LEFT JOIN plh.plh_fct_factor_sku f
       ON f.fct_pro_codigo      = d.pld_pro_codigo
      AND f.fct_tienda_codigo   = p.pla_tienda_codigo
      AND f.fct_codigo_neg      = p.pla_codigo_neg
      AND f.fct_anio_proyectado = YEAR(p.pla_fecha)
      AND f.fct_mes_proyectado  = MONTH(p.pla_fecha)
WHERE p.pla_fecha  >= @FechaDesde
  AND p.pla_estado <> 2;

-- Idempotencia: solo lo que realmente cambia
DELETE FROM #Ajuste WHERE proyectado_anterior = proyectado_nuevo;

-- Protección: si el producto tenía proyección pero HOY no se encuentra su factor SKU
-- (o la venta de PDS), no se puede recalcular: NO se toca (quedaría en 0). Se lista aparte.
SELECT pld_codigo_neg, pld_tienda_codigo, pld_fecha,
       COUNT(*)                 AS productos_sin_recalculo,
       SUM(proyectado_anterior) AS total_que_no_se_toca
FROM #Ajuste
WHERE proyectado_nuevo = 0 AND proyectado_anterior > 0
GROUP BY pld_codigo_neg, pld_tienda_codigo, pld_fecha
ORDER BY pld_codigo_neg, pld_tienda_codigo, pld_fecha;

DELETE FROM #Ajuste WHERE proyectado_nuevo = 0 AND proyectado_anterior > 0;

-- ─── Control ANTES: planes y productos que se van a corregir ───
SELECT pld_codigo_neg, pld_tienda_codigo, pld_fecha,
       COUNT(*)                 AS productos,
       SUM(proyectado_anterior) AS total_anterior,
       SUM(proyectado_nuevo)    AS total_nuevo
FROM #Ajuste
GROUP BY pld_codigo_neg, pld_tienda_codigo, pld_fecha
ORDER BY pld_codigo_neg, pld_tienda_codigo, pld_fecha;

-- ─── 2. Horneadas estándar: misma proporción que el total del producto ───
UPDATE ph
SET ph.plh_proyeccion = CASE
        WHEN a.proyectado_anterior > 0
        THEN CAST(ph.plh_proyeccion * a.proyectado_nuevo / a.proyectado_anterior AS DECIMAL(18,4))
        ELSE 0
    END
FROM plh.plh_plh_plan_horneada ph
INNER JOIN #Ajuste a
        ON a.pld_codigo_neg    = ph.plh_codigo_neg
       AND a.pld_tienda_codigo = ph.plh_tienda_codigo
       AND a.pld_fecha         = ph.plh_fecha
       AND a.pld_pro_codigo    = ph.plh_pro_codigo
INNER JOIN plh.plh_hor_horneadas h
        ON h.hor_codigo_neg        = ph.plh_codigo_neg
       AND h.hor_tienda_codigo     = ph.plh_tienda_codigo
       AND h.hor_numero_secuencia  = ph.plh_hor_numero_secuencia
       AND h.hor_es_extraordinaria = 0;

SELECT @@ROWCOUNT AS horneadas_actualizadas;

-- ─── 3. Total del producto ───
UPDATE d
SET d.pld_proyectado_vender = a.proyectado_nuevo
FROM plh.plh_pld_plan_detalle d
INNER JOIN #Ajuste a
        ON a.pld_codigo_neg    = d.pld_codigo_neg
       AND a.pld_tienda_codigo = d.pld_tienda_codigo
       AND a.pld_fecha         = d.pld_fecha
       AND a.pld_pro_codigo    = d.pld_pro_codigo;

SELECT @@ROWCOUNT AS productos_actualizados;

-- ─── Control DESPUÉS ───
-- a) Caso reportado: 2089 en SMSV 503163 (antes ~6,996 = 350 bolsas; ahora ~897 = 45 bolsas)
SELECT d.pld_fecha, d.pld_pro_codigo, d.pld_proyectado_vender,
       d.pld_proyectado_vender / 20.0 AS bolsas
FROM plh.plh_pld_plan_detalle d
WHERE d.pld_codigo_neg = N'2' AND d.pld_tienda_codigo = 503163
  AND d.pld_pro_codigo = N'2089' AND d.pld_fecha >= @FechaDesde
ORDER BY d.pld_fecha;

-- b) Cuadre: suma de horneadas estándar vs total del producto (solo redondeo: hasta ±0.05)
SELECT a.pld_codigo_neg, a.pld_tienda_codigo, a.pld_fecha, a.pld_pro_codigo,
       a.proyectado_nuevo,
       SUM(ph.plh_proyeccion)                      AS suma_horneadas,
       a.proyectado_nuevo - SUM(ph.plh_proyeccion) AS diferencia
FROM #Ajuste a
INNER JOIN plh.plh_plh_plan_horneada ph
        ON ph.plh_codigo_neg    = a.pld_codigo_neg
       AND ph.plh_tienda_codigo = a.pld_tienda_codigo
       AND ph.plh_fecha         = a.pld_fecha
       AND ph.plh_pro_codigo    = a.pld_pro_codigo
INNER JOIN plh.plh_hor_horneadas h
        ON h.hor_codigo_neg        = ph.plh_codigo_neg
       AND h.hor_tienda_codigo     = ph.plh_tienda_codigo
       AND h.hor_numero_secuencia  = ph.plh_hor_numero_secuencia
       AND h.hor_es_extraordinaria = 0
GROUP BY a.pld_codigo_neg, a.pld_tienda_codigo, a.pld_fecha, a.pld_pro_codigo, a.proyectado_nuevo
HAVING ABS(a.proyectado_nuevo - SUM(ph.plh_proyeccion)) > 0.05;   -- debe salir VACÍO

SELECT @@TRANCOUNT AS transaccion_abierta;   -- debe ser 1

-- Si todo cuadra:
-- COMMIT TRANSACTION;
-- Si algo no cuadra:
-- ROLLBACK TRANSACTION;
-- Al final, SELECT @@TRANCOUNT; debe dar 0.
