-- ════════════════════════════════════════════════════════════════════════════════════
-- HOT FIX — sm_backoffice_op — Control de Repostería: cierre de cantidad final con Pedido Extra
-- ════════════════════════════════════════════════════════════════════════════════════
--
-- PROBLEMA
--   El Pedido Extra (secuencia de horneada 900-999) se recepciona y cierra en su propio
--   flujo: no entra en Control de Repostería ni lleva Cantidad Final. La pantalla ya lo
--   excluye, pero plh_rot_CerrarFinal lo contaba como faltante y bloqueaba el cierre con
--   "faltan N producto(s) sin Cantidad Final registrada".
--   Caso: tienda 209, negocio 1, 02/12/2026 — producto 2184, secuencia 900.
--
-- SOLUCIÓN
--   Se agrega a la validación de faltantes: e.prh_hor_numero_secuencia NOT BETWEEN 900 AND 999
--   (mismo criterio que la pantalla y que la validación de días pendientes).
--   La API (smb_net, RotacionRepository.ContarFaltantesCantidadFinalAsync) lleva el mismo
--   cambio: deben salir JUNTOS, si no la API sigue bloqueando antes de llegar al SP.
--
-- CÓMO CORRER
--   1. Abrir en una ventana NUEVA conectada a sm_backoffice_op.
--   2. Ejecutar completo: corre en transacción y NO confirma solo.
--   3. Revisar los controles del final:
--        aplica_filtro_pedido_extra = 1
--        faltantes_209_02dic        = 0
--        transaccion_abierta        = 1
--   4. En LA MISMA ventana: COMMIT TRANSACTION; (o ROLLBACK TRANSACTION; si algo no cuadra).
--   5. SELECT @@TRANCOUNT; debe dar 0. Mientras la transacción esté abierta nadie puede
--      cerrar cantidades finales en la app.
--
-- Idempotente (CREATE OR ALTER): se puede correr dos veces sin romper nada.
--
-- VOLVER ATRÁS
--   Recrear el SP desde Plan de hornos_V3/06_ControlReposteria.sql del commit c1d4f84.
-- ════════════════════════════════════════════════════════════════════════════════════

USE [sm_backoffice_op];
GO

BEGIN TRANSACTION;
GO

CREATE OR ALTER PROCEDURE [plh].[plh_rot_CerrarFinal]
    @CodigoNeg      NVARCHAR(20),
    @TiendaCodigo   INT,
    @Fecha          DATE,
    @UsuarioCodigo  NVARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (
        SELECT 1 FROM plh.plh_prc_procesos
        WHERE prc_fecha         = @Fecha
          AND prc_tienda_codigo = @TiendaCodigo
          AND prc_codigo_neg    = @CodigoNeg
    )
    BEGIN
        RAISERROR('No existe proceso para esta fecha y tienda.', 16, 1);
        RETURN;
    END

    IF EXISTS (
        SELECT 1 FROM plh.plh_prc_procesos
        WHERE prc_fecha           = @Fecha
          AND prc_tienda_codigo   = @TiendaCodigo
          AND prc_codigo_neg      = @CodigoNeg
          AND prc_estado_rotacion >= 1
    )
    BEGIN
        RAISERROR('Las cantidades finales ya fueron cerradas para esta fecha y tienda.', 16, 1);
        RETURN;
    END

    -- Antes esta validación solo vivía en el frontend (botón deshabilitado mientras
    -- faltaba algún producto): un botón deshabilitado no es una garantía real — un
    -- estado stale, una condición de carrera con el guardado con debounce de Cantidad
    -- Final, u otro camino cualquiera hacia este SP podían cerrar con productos en
    -- blanco. Mismo criterio de "línea a completar" que usa GetRotacionesQueryHandler
    -- para pintar la pantalla: todo producto con control de repostería cuya horneada
    -- ya salió del horno (prh_fecha_fin_horneado NOT NULL) debe tener Cantidad Final.
    -- Pedido Extra (secuencia 900-999) se recepciona y cierra en su propio flujo: no
    -- entra en Control de Repostería ni lleva Cantidad Final, por eso se excluye.
    DECLARE @Faltantes INT;
    SELECT @Faltantes = COUNT(*)
    FROM plh.plh_prh_proceso_horneado_encabezado e
    INNER JOIN plh.plh_cat_catalogo_productos c
        ON  c.cat_pro_codigo    = e.prh_pro_codigo
        AND c.cat_codigo_neg    = e.prh_codigo_neg
        AND c.cat_tienda_codigo IN (0, e.prh_tienda_codigo)
    WHERE e.prh_codigo_neg               = @CodigoNeg
      AND e.prh_tienda_codigo            = @TiendaCodigo
      AND e.prh_fecha                    = @Fecha
      AND e.prh_fecha_fin_horneado       IS NOT NULL
      AND c.cat_aplica_control_reposteria = 1
      AND e.prh_hor_numero_secuencia NOT BETWEEN 900 AND 999
      AND NOT EXISTS (
            SELECT 1 FROM plh.plh_rot_rotacion r
            WHERE r.rot_codigo_neg           = e.prh_codigo_neg
              AND r.rot_tienda_codigo        = e.prh_tienda_codigo
              AND r.rot_fecha                = e.prh_fecha
              AND r.rot_pro_codigo           = e.prh_pro_codigo
              AND r.rot_hor_numero_secuencia = e.prh_hor_numero_secuencia
              AND r.rot_es_transferencia     = 0
              AND r.rot_cantidad_final       IS NOT NULL
      );

    IF @Faltantes > 0
    BEGIN
        RAISERROR('No se puede cerrar: faltan %d producto(s) sin Cantidad Final registrada para esta fecha.', 16, 1, @Faltantes);
        RETURN;
    END

    UPDATE plh.plh_prc_procesos
    SET prc_estado_rotacion      = 1,
        prc_fecha_cierre_final   = GETDATE(),
        prc_usuario_cierre_final = @UsuarioCodigo
    WHERE prc_fecha         = @Fecha
      AND prc_tienda_codigo = @TiendaCodigo
      AND prc_codigo_neg    = @CodigoNeg;
END;
GO

-- ─── CONTROLES ──────────────────────────────────────────────────────────────────────
SELECT
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID('plh.plh_rot_CerrarFinal'))
              LIKE '%NOT BETWEEN 900 AND 999%' THEN 1 ELSE 0 END AS aplica_filtro_pedido_extra,
    (
        SELECT COUNT(*)
        FROM plh.plh_prh_proceso_horneado_encabezado e
        INNER JOIN plh.plh_cat_catalogo_productos c
            ON  c.cat_pro_codigo    = e.prh_pro_codigo
            AND c.cat_codigo_neg    = e.prh_codigo_neg
            AND c.cat_tienda_codigo IN (0, e.prh_tienda_codigo)
        WHERE e.prh_codigo_neg               = N'1'
          AND e.prh_tienda_codigo            = 209
          AND e.prh_fecha                    = '2026-12-02'
          AND e.prh_fecha_fin_horneado       IS NOT NULL
          AND c.cat_aplica_control_reposteria = 1
          AND e.prh_hor_numero_secuencia NOT BETWEEN 900 AND 999
          AND NOT EXISTS (
                SELECT 1 FROM plh.plh_rot_rotacion r
                WHERE r.rot_codigo_neg           = e.prh_codigo_neg
                  AND r.rot_tienda_codigo        = e.prh_tienda_codigo
                  AND r.rot_fecha                = e.prh_fecha
                  AND r.rot_pro_codigo           = e.prh_pro_codigo
                  AND r.rot_hor_numero_secuencia = e.prh_hor_numero_secuencia
                  AND r.rot_es_transferencia     = 0
                  AND r.rot_cantidad_final       IS NOT NULL)
    ) AS faltantes_209_02dic,
    @@TRANCOUNT AS transaccion_abierta;
GO

-- Si los controles cuadran, en ESTA MISMA ventana:
-- COMMIT TRANSACTION;
-- Si algo no cuadra:
-- ROLLBACK TRANSACTION;
-- Verificar al final: SELECT @@TRANCOUNT;  -- debe dar 0
