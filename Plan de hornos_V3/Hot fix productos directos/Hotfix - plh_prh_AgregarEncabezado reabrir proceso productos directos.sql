-- ════════════════════════════════════════════════════════════════════════════════════
-- HOT FIX — sm_backoffice_op — Plan de Hornos: Enviar productos directos con proceso FINALIZADO
-- ════════════════════════════════════════════════════════════════════════════════════
--
-- PROBLEMA
--   La horneada de Productos Directos (hor_solo_productos_directos = 1) no se bloquea por
--   hora: se puede capturar y guardar en el plan en cualquier momento del día. Pero cuando
--   todas las horneadas regulares terminan, Proceso de Hornos cierra el proceso
--   automáticamente (prc_estado = 2). Si después se agrega un producto directo al plan y se
--   presiona "Enviar", plh_prh_AgregarEncabezado lo rechaza con
--   "El proceso no existe o no está EN_PROCESO." y la app muestra "server error".
--   Guardar sí funciona, porque solo actualiza el plan.
--   Caso: tienda 183, negocio 1, 21/12/2026 — usuario 12283, horneada 6, productos
--   2014, 2049, 2026 y 2184. El proceso cerró a las 16:07:42 y el primer guardado fue a
--   las 16:07:54.
--
-- SOLUCIÓN
--   Si el proceso está FINALIZADO, el producto va a una horneada de Productos Directos, no
--   es Pedido Extra y las cantidades finales del día NO están cerradas
--   (prc_estado_rotacion = 0), el SP reabre el proceso (mismo UPDATE que
--   plh_prc_ReabrirProceso) y agrega el encabezado. La reapertura y el INSERT van en la
--   misma transacción: si el INSERT falla, el proceso no queda reabierto.
--   Si las cantidades finales ya se cerraron, se rechaza con un mensaje claro.
--   Horneadas regulares, proceso inexistente, Pedido Extra y duplicados: sin cambios.
--   Al completar las horneadas, el cierre automático de la pantalla lo vuelve a FINALIZAR.
--   Se agrega SET XACT_ABORT ON: si un INSERT falla dentro de una transacción (reapertura
--   o Pedido Extra), se revierte completa y no queda abierta en la conexión.
--   No requiere cambios en smb_net ni en smb_react.
--
-- CÓMO CORRER
--   1. Abrir en una ventana NUEVA conectada a sm_backoffice_op.
--   2. Ejecutar SOLO el bloque "0. RESPALDO" y guardar el resultado. Compararlo contra
--      Plan de hornos_V3/04_Proceso.sql: si la versión de prod es distinta, DETENERSE.
--   3. Ejecutar el resto completo: corre en transacción y NO confirma solo.
--   4. Revisar los controles del final:
--        aplica_reapertura_directos = 1
--        transaccion_abierta        = 1
--        (Tienda 183 / 21-12, solo informativo)
--          estado_proceso_183       = 2  (FINALIZADO)
--          estado_rotacion_183      = 0  (si es 1, el reenvío dará el mensaje de cierre)
--          estado_plan_183          ≠ 2  (si es 2 = Cerrado, la app no deja enviar)
--          directos_sin_enviar_183  = 4
--   5. En LA MISMA ventana: COMMIT TRANSACTION; (o ROLLBACK TRANSACTION; si algo no cuadra).
--   6. SELECT @@TRANCOUNT; debe dar 0. Mientras la transacción esté abierta, ninguna
--      tienda puede enviar su plan ni registrar Pedido Extra.
--   7. Después del COMMIT: el usuario de la tienda 183 abre el plan del 21/12 y presiona
--      "Enviar". El proceso del 21/12 se reabre con los 4 productos pendientes de procesar.
--
-- Idempotente (CREATE OR ALTER): se puede correr dos veces sin romper nada.
--
-- VOLVER ATRÁS
--   Recrear el SP con el resultado guardado en el paso 2, o desde
--   Plan de hornos_V3/04_Proceso.sql del commit 2bf5f6e.
-- ════════════════════════════════════════════════════════════════════════════════════

USE [sm_backoffice_op];
GO


BEGIN TRANSACTION;
GO

-- Fila por fila (la versión batch/JSON quedó descartada — ver
-- Backup_plh_prh_AgregarEncabezado_original.sql, esta es la misma base).
--
-- @EsExtraordinario (Pedido Extra, rango 900-999 por tienda/fecha): cuando viene en 1,
-- el SP IGNORA @HorNumeroSecuencia y asigna el siguiente número libre del rango —
-- serializado con sp_getapplock para que dos envíos simultáneos no obtengan el mismo
-- número. Así cada envío de Pedido Extra del mismo producto/día cae en una fila nueva
-- e independiente en vez de pisar/reabrir una anterior.
--
-- Productos Directos: la horneada no se bloquea por hora, así que se puede enviar
-- después de que el proceso del día quedó FINALIZADO (cierre automático). En ese caso
-- se reabre el proceso, salvo que las cantidades finales del día ya estén cerradas.
CREATE OR ALTER PROCEDURE [plh].[plh_prh_AgregarEncabezado]
    @CodigoNeg              NVARCHAR(20),
    @TiendaCodigo           INT,
    @Fecha                  DATE,
    @ProCodigo              NVARCHAR(50),
    @HorNumeroSecuencia     INT,
    @CantidadBolsas         DECIMAL(18,4),
    @RackAsignado           NVARCHAR(50)  = NULL,
    @Observaciones          NVARCHAR(500) = NULL,
    @UsuarioCodigo          NVARCHAR(50),
    @NumeroCheck            NVARCHAR(50)  = NULL,
    @EsExtraordinario       BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @EstadoProceso  INT;
    DECLARE @EstadoRotacion INT;
    DECLARE @ReabrirProceso BIT = 0;

    SELECT @EstadoProceso  = prc_estado,
           @EstadoRotacion = prc_estado_rotacion
    FROM plh.plh_prc_procesos
    WHERE prc_codigo_neg    = @CodigoNeg
      AND prc_tienda_codigo = @TiendaCodigo
      AND prc_fecha         = @Fecha;

    IF @EstadoProceso = 2
       AND @EsExtraordinario = 0
       AND EXISTS (
            SELECT 1 FROM plh.plh_hor_horneadas
            WHERE hor_codigo_neg              = @CodigoNeg
              AND hor_tienda_codigo           = @TiendaCodigo
              AND hor_numero_secuencia        = @HorNumeroSecuencia
              AND hor_solo_productos_directos = 1
       )
    BEGIN
        IF @EstadoRotacion >= 1
        BEGIN
            RAISERROR('Las cantidades finales del día ya fueron cerradas; no se pueden agregar productos directos.', 16, 1);
            RETURN;
        END

        SET @ReabrirProceso = 1;
    END
    ELSE IF @EstadoProceso IS NULL OR @EstadoProceso <> 1
    BEGIN
        RAISERROR('El proceso no existe o no está EN_PROCESO.', 16, 1);
        RETURN;
    END

    IF @EsExtraordinario = 1
    BEGIN
        DECLARE @LockResource NVARCHAR(200) =
            CONCAT('PedidoExtra_', @CodigoNeg, '_', @TiendaCodigo, '_', CONVERT(NVARCHAR(10), @Fecha, 23));
        DECLARE @LockResult INT;

        BEGIN TRANSACTION;

        EXEC @LockResult = sp_getapplock
            @Resource = @LockResource, @LockMode = 'Exclusive',
            @LockOwner = 'Transaction', @LockTimeout = 5000;

        IF @LockResult < 0
        BEGIN
            ROLLBACK TRANSACTION;
            RAISERROR('No se pudo registrar el Pedido Extra, intenta de nuevo en unos segundos.', 16, 1);
            RETURN;
        END

        SELECT @HorNumeroSecuencia = ISNULL(MAX(prh_hor_numero_secuencia), 899) + 1
        FROM plh.plh_prh_proceso_horneado_encabezado
        WHERE prh_codigo_neg          = @CodigoNeg
          AND prh_tienda_codigo       = @TiendaCodigo
          AND prh_fecha               = @Fecha
          AND prh_hor_numero_secuencia BETWEEN 900 AND 999;

        IF @HorNumeroSecuencia > 999
        BEGIN
            ROLLBACK TRANSACTION;
            RAISERROR('Se alcanzó el máximo de Pedidos Extra para esta tienda y fecha.', 16, 1);
            RETURN;
        END
    END
    ELSE IF EXISTS (
        SELECT 1 FROM plh.plh_prh_proceso_horneado_encabezado
        WHERE prh_codigo_neg          = @CodigoNeg
          AND prh_tienda_codigo       = @TiendaCodigo
          AND prh_fecha               = @Fecha
          AND prh_pro_codigo          = @ProCodigo
          AND prh_hor_numero_secuencia = @HorNumeroSecuencia
    )
    BEGIN
        RAISERROR('El producto ya fue agregado a esta horneada en el proceso actual.', 16, 1);
        RETURN;
    END

    DECLARE @EstadoFermentacionInicial INT;
    SELECT @EstadoFermentacionInicial = CASE WHEN cat_requiere_fermentacion = 1 THEN 0 ELSE 2 END
    FROM plh.plh_cat_catalogo_productos
    WHERE cat_pro_codigo    = @ProCodigo
      AND cat_codigo_neg    = @CodigoNeg
      AND cat_tienda_codigo IN (0, @TiendaCodigo)
      AND cat_activo        = 1;

    -- Si el producto no está en el catálogo activo, asumir que requiere fermentación (estado 0 = Pendiente)
    SET @EstadoFermentacionInicial = ISNULL(@EstadoFermentacionInicial, 0);

    DECLARE @OmitioFermentacion BIT = CASE WHEN @EstadoFermentacionInicial = 2 THEN 1 ELSE 0 END;

    -- Reapertura y alta del encabezado en la misma transacción (Productos Directos).
    IF @ReabrirProceso = 1
    BEGIN
        BEGIN TRANSACTION;

        UPDATE plh.plh_prc_procesos
        SET prc_estado              = 1,
            prc_fecha_fin           = NULL,
            prc_usuario_fin_codigo  = NULL
        WHERE prc_codigo_neg    = @CodigoNeg
          AND prc_tienda_codigo = @TiendaCodigo
          AND prc_fecha         = @Fecha
          AND prc_estado        = 2;
    END

    INSERT INTO plh.plh_prh_proceso_horneado_encabezado (
        prh_codigo_neg, prh_tienda_codigo, prh_fecha,
        prh_pro_codigo, prh_hor_numero_secuencia, prh_cantidad_bolsas,
        prh_estado_fermentacion, prh_omitio_fermentacion,
        prh_rack_asignado, prh_observaciones, prh_numero_check,
        prh_fecha_actualizacion, prh_usuario_actualizacion_codigo
    )
    VALUES (
        @CodigoNeg, @TiendaCodigo, @Fecha,
        @ProCodigo, @HorNumeroSecuencia, @CantidadBolsas,
        @EstadoFermentacionInicial, @OmitioFermentacion,
        @RackAsignado, @Observaciones, @NumeroCheck,
        GETDATE(), @UsuarioCodigo
    );

    IF @EsExtraordinario = 1 OR @ReabrirProceso = 1
        COMMIT TRANSACTION;

    SELECT @CodigoNeg AS prh_codigo_neg, @TiendaCodigo AS prh_tienda_codigo,
           @Fecha AS prh_fecha, @ProCodigo AS prh_pro_codigo,
           @HorNumeroSecuencia AS prh_hor_numero_secuencia;
END;
GO

-- ─── CONTROLES ──────────────────────────────────────────────────────────────────────
SELECT
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID('plh.plh_prh_AgregarEncabezado'))
              LIKE '%hor_solo_productos_directos = 1%' THEN 1 ELSE 0 END AS aplica_reapertura_directos,
    @@TRANCOUNT AS transaccion_abierta,
    prc.prc_estado          AS estado_proceso_183,
    prc.prc_estado_rotacion AS estado_rotacion_183,
    (
        SELECT pla_estado FROM plh.plh_pla_planes
        WHERE pla_codigo_neg = N'1' AND pla_tienda_codigo = 183 AND pla_fecha = '2026-12-21'
    ) AS estado_plan_183,
    (
        SELECT COUNT(*)
        FROM plh.plh_plh_plan_horneada ph
        INNER JOIN plh.plh_hor_horneadas h
            ON  h.hor_codigo_neg              = ph.plh_codigo_neg
            AND h.hor_tienda_codigo           = ph.plh_tienda_codigo
            AND h.hor_numero_secuencia        = ph.plh_hor_numero_secuencia
            AND h.hor_solo_productos_directos = 1
        WHERE ph.plh_codigo_neg       = N'1'
          AND ph.plh_tienda_codigo    = 183
          AND ph.plh_fecha            = '2026-12-21'
          AND ph.plh_cantidad_hornear > 0
          AND NOT EXISTS (
                SELECT 1 FROM plh.plh_prh_proceso_horneado_encabezado e
                WHERE e.prh_codigo_neg           = ph.plh_codigo_neg
                  AND e.prh_tienda_codigo        = ph.plh_tienda_codigo
                  AND e.prh_fecha                = ph.plh_fecha
                  AND e.prh_pro_codigo           = ph.plh_pro_codigo
                  AND e.prh_hor_numero_secuencia = ph.plh_hor_numero_secuencia)
    ) AS directos_sin_enviar_183
FROM plh.plh_prc_procesos prc
WHERE prc.prc_codigo_neg    = N'1'
  AND prc.prc_tienda_codigo = 183
  AND prc.prc_fecha         = '2026-12-21';
GO

-- Si los controles cuadran, en ESTA MISMA ventana:
-- COMMIT TRANSACTION;
-- Si algo no cuadra:
-- ROLLBACK TRANSACTION;
-- Verificar al final: SELECT @@TRANCOUNT;  -- debe dar 0
