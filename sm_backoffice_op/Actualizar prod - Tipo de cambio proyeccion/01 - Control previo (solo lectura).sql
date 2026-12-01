-- =============================================
-- 01 - Control previo (SOLO LECTURA) — Tipo de cambio en proyección del Plan de Hornos
-- No escribe nada. Correr ANTES de 02 y 03.
-- =============================================

USE [sm_backoffice_op];
GO

DECLARE @TasaCambioGtqUsd DECIMAL(18,4) = 7.8;
DECLARE @FechaDesde DATE = CAST(SYSDATETIMEOFFSET() AT TIME ZONE 'Central America Standard Time' AS DATE);

-- A) Negocios a los que aplica la conversión (deben salir SMSV y SMUS)
SELECT n.neg_codigo, n.neg_alias, n.neg_nombre, n.neg_moneda
FROM plh.Vw_plh_neg_Negocios n
WHERE n.neg_moneda = 'USD';

-- B) Versión del SP en prod: las dos columnas deben salir en 1.
--    Si alguna sale 0, el SP de prod NO es la versión del repo: DETENERSE y comparar
--    con EXEC sp_helptext 'plh.plh_pla_GenerarPlan' antes de correr el 02.
SELECT
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID('plh.plh_pla_GenerarPlan'))
              LIKE '%Reparto por ventanas de venta SECUENCIALES%' THEN 1 ELSE 0 END AS base_reparto_secuencial,
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID('plh.plh_pla_GenerarPlan'))
              LIKE '%hor_es_extraordinaria%' THEN 1 ELSE 0 END AS base_extraordinarias,
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID('plh.plh_pla_GenerarPlan'))
              LIKE '%@TasaCambioGtqUsd%' THEN 1 ELSE 0 END AS ya_tiene_tipo_cambio;

-- C) Planes de negocios USD desde hoy (Guatemala) que el 03 va a ajustar (estado <> 2 CERRADO)
SELECT p.pla_codigo_neg, n.neg_alias, p.pla_tienda_codigo, p.pla_fecha, p.pla_estado,
       vp.venta_pds_gtq,
       CAST(vp.venta_pds_gtq / @TasaCambioGtqUsd AS DECIMAL(18,4)) AS venta_usd,
       vp.filas_pds,                        -- debe ser 1; si es > 1 la venta del día está duplicada en PDS
       tot.proyectado_actual
FROM plh.plh_pla_planes p
INNER JOIN plh.Vw_plh_neg_Negocios n
        ON CAST(n.neg_codigo AS NVARCHAR(20)) = p.pla_codigo_neg
       AND n.neg_moneda = 'USD'
OUTER APPLY (
    SELECT MAX(v.venta_proyectada) AS venta_pds_gtq, COUNT(*) AS filas_pds
    FROM plh.Vw_Vista_Venta_proyectada v
    WHERE v.negocio = n.neg_alias AND v.tienda = p.pla_tienda_codigo AND v.fecha = p.pla_fecha
) vp
OUTER APPLY (
    SELECT SUM(d.pld_proyectado_vender) AS proyectado_actual
    FROM plh.plh_pld_plan_detalle d
    WHERE d.pld_codigo_neg = p.pla_codigo_neg AND d.pld_tienda_codigo = p.pla_tienda_codigo
      AND d.pld_fecha = p.pla_fecha
) tot
WHERE p.pla_fecha  >= @FechaDesde
  AND p.pla_estado <> 2
ORDER BY n.neg_alias, p.pla_tienda_codigo, p.pla_fecha;

-- D) Caso reportado: 2089 en SMSV 503163 (hoy ~6,996 = 350 bolsas; esperado ~897 = 45 bolsas)
SELECT d.pld_fecha, d.pld_pro_codigo, d.pld_proyectado_vender,
       d.pld_proyectado_vender / 20.0 AS bolsas
FROM plh.plh_pld_plan_detalle d
WHERE d.pld_codigo_neg = N'2' AND d.pld_tienda_codigo = 503163
  AND d.pld_pro_codigo = N'2089' AND d.pld_fecha >= @FechaDesde
ORDER BY d.pld_fecha;
