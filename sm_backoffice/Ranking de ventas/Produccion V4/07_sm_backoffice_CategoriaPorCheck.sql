-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE (Managed Instance), base sm_backoffice ███
-- 07 · Categoría por check: cada factura se reparte con los productos de SU check
--
-- Por qué: el Ranking muestra la venta HASTA EL MOMENTO de la actualización: solo lo facturado. Con el
-- 03, el total ya era eso, pero la categoría se repartía con la mezcla de TODOS los productos del día en
-- el GNDITEM, incluidos los de checks abiertos (mesas sin pagar): Restaurante salía unos puntos arriba
-- hasta el cierre. Ahora la categoría sigue la misma regla que el total.
--
-- Reglas (lo demás igual que el 03: documentos, montos, signos, propina, bloques y redondeo):
--   1. Cada factura se reparte con los productos de su check (GNDITEM.CHECK = CheckNumber de la factura):
--      sin propina (999323), con la tabla de productos del 01; producto sin catálogo → Otros. Si un check
--      tiene varias facturas, todas llevan la mezcla de ese check.
--   2. Un check de reembolso (productos en negativo) se reparte con sus categorías en valor absoluto.
--   3. Factura cuyo check no trae productos (o suman 0): mezcla del día, armada SOLO con los checks
--      facturados. Sin venta por producto en la corrida: la última mezcla guardada del día; si no hay,
--      la tienda queda en ERROR y no se graba (igual que el 03).
--   4. Los conteos (ventas y reembolsos) van completos a la categoría mayor de CADA factura.
--   La mezcla del día que se guarda en vta.rvt_mcp_mezcla_categoria_producto ahora es solo de los checks
--   facturados (sirve para consultar y como respaldo).
--
-- Objetos:
--   1. vta.rvd_DocumentosGT / SV / Gndsale (cambian): llenan el check de cada factura en #documentos.
--   2. vta.rvd_RepartirDocumentosPorMezcla (cambia): reparte cada documento con la mezcla de su check
--      (#mezcla_check) o, si no tiene, con la del día (#mezcla_categoria).
--   3. vta.rvd_CategorizarPorProducto (cambia): lee por check (SP del 06 en KIO, o GNDITEM central con
--      @origen = 'aloha') y arma las dos mezclas. Nuevo OUTPUT @documentos_mezcla_dia.
--   4. vta.rvd_ImportarVentaRanking (cambia): #documentos con el check; la simulación y la bitácora dicen
--      cuántas facturas usaron la mezcla del día. El job no cambia.
-- El histórico ya grabado (04, 05) no cambia.
--
-- Cómo correrlo:
--   0. Antes: 06 confirmado en KIO y su prueba de cobertura revisada.
--   1. Justo después de que termine una corrida del job. Ventana NUEVA en sm_backoffice. Ejecutar completo:
--      corre en transacción y NO confirma solo (mientras esté abierta, el job espera).
--   2. Revisar: prueba_reparto = OK y el control final (todas las columnas en 1).
--   3. En LA MISMA ventana: COMMIT TRANSACTION; enseguida.
--   4. Simulación y seguimiento: abajo, comentados.
-- Siguiente paso: 08 (KIO), elimina SP_ObtenerVentaItemRanking del 02, que ya no usa nada.
-- Volver atrás: correr el 03 otra vez (vuelve a la mezcla del día); si ya se corrió el 08, antes el 02
-- en KIO. Emergencia total (caja): 99.
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_backoffice;
GO
SET XACT_ABORT ON;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
-- El SP de KIO se busca con SQL dinámico: si KIO no responde, el error se atrapa y no se ejecuta nada.
DECLARE @existe_sp_kio BIT = 0;
BEGIN TRY
    EXEC sp_executesql
        N'SELECT @existe = CASE WHEN EXISTS (
                               SELECT 1 FROM [10.138.58.142].[sm_pos].[sys].[procedures]
                               WHERE [name] = N''SP_ObtenerVentaItemCheckRanking'') THEN 1 ELSE 0 END;',
        N'@existe BIT OUTPUT', @existe = @existe_sp_kio OUTPUT;
END TRY
BEGIN CATCH
    SET @existe_sp_kio = 0;
END CATCH;

DECLARE @def_importacion NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_ImportarVentaRanking'));
DECLARE @def_categoria   NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_CategorizarPorProducto'));
DECLARE @productos_catalogo BIGINT =
    (SELECT SUM(p.rows) FROM sys.partitions p
     WHERE p.object_id = OBJECT_ID(N'vta.rvt_pca_producto_categoria') AND p.index_id IN (0, 1));
DECLARE @aloha_tiene_check BIT =
    CASE WHEN EXISTS (SELECT 1 FROM [ALOHA].sys.columns c
                      WHERE c.object_id = OBJECT_ID(N'[ALOHA].[dbo].[GNDITEM]') AND c.name = N'CHECK')
         THEN 1 ELSE 0 END;

DECLARE @error NVARCHAR(4000) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN DB_NAME() <> N'sm_backoffice'
            THEN N'La ventana no está en la base sm_backoffice'
        WHEN ISNULL(@productos_catalogo, 0) = 0
            THEN N'La tabla de productos vta.rvt_pca_producto_categoria no existe o está vacía: correr y confirmar el 01'
        WHEN @existe_sp_kio = 0
            THEN N'No se encontró SP_ObtenerVentaItemCheckRanking en KIO (correr y confirmar el 06) o KIO no responde'
        WHEN OBJECT_ID(N'vta.rvt_mcp_mezcla_categoria_producto', N'U') IS NULL
            THEN N'No existe vta.rvt_mcp_mezcla_categoria_producto: correr y confirmar el 03'
        WHEN OBJECT_ID(N'vta.rvd_GuardarDocumentos', N'P') IS NULL
            THEN N'No existe vta.rvd_GuardarDocumentos (Produccion V2/10)'
        WHEN @def_categoria IS NULL
          OR (@def_categoria NOT LIKE N'%SP_ObtenerVentaItemRanking%' AND @def_categoria NOT LIKE N'%SP_ObtenerVentaItemCheckRanking%')
            THEN N'vta.rvd_CategorizarPorProducto no es la del 03 (ni la de este script): correr y confirmar el 03'
        WHEN @def_importacion IS NULL
          OR @def_importacion NOT LIKE N'%@simular%'
          OR @def_importacion NOT LIKE N'%vta.rvd_CategorizarPorProducto%'
          OR @def_importacion NOT LIKE N'%2026-10-29%'
            THEN N'La versión actual de vta.rvd_ImportarVentaRanking no es la del 03 (ni la de este script): revisarla antes de reemplazarla'
        WHEN @aloha_tiene_check = 0
            THEN N'La copia [ALOHA].[dbo].[GNDITEM] no tiene la columna CHECK: avisar antes de seguir'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

-- ─── 1. Documentos con su check ─────────────────────────────────────────────────────
-- Mismas reglas de venta que el 03. Lo único que cambia: cada documento lleva su check (check_number)
-- para cruzarlo con el GNDITEM. La categoría la pone vta.rvd_CategorizarPorProducto.

-- GT: facturas (1 suma, 10 resta). Lee #stg_gt.
-- La propina viene por check: se reparte entre los documentos del mismo check y tipo según su TotalTxn.
-- En un reembolso (10) la propina viene negativa y sus montos en positivo: se usa su valor absoluto y el
-- signo lo aplica el reembolso, igual que Aloha. Factor = (TotalTxn - propina) / TotalTxn.
CREATE OR ALTER PROCEDURE vta.rvd_DocumentosGT
AS
BEGIN
    SET NOCOUNT ON;

    INSERT INTO #documentos (
        categoria, es_reembolso, cuenta_venta,
        venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento, check_number)
    SELECT CAST(NULL AS VARCHAR(20)),  -- categoría: la pone vta.rvd_CategorizarPorProducto
           CASE WHEN g.tipo = '10' THEN 1 ELSE 0 END,
           CASE WHEN g.tipo = '1'  THEN 1 ELSE 0 END,
           s.signo * g.TaxableAmount * f.factor,
           s.signo * g.TotalTax * f.factor,
           s.signo * (g.TotalTxn - g.propina),
           s.signo * g.propina,
           CASE WHEN g.tipo = '10' THEN g.TaxableAmount * f.factor ELSE 0 END,
           g.SysDate,
           g.CheckNumber
    FROM (
        SELECT x.*,
               CASE WHEN x.PropinaCheck <> 0 THEN
                        CASE WHEN x.tipo = '10' THEN ABS(x.PropinaCheck) ELSE x.PropinaCheck END *
                        CASE WHEN SUM(x.TotalTxn) OVER (PARTITION BY x.CheckNumber, x.tipo) = 0
                             THEN 1.0 / COUNT(*) OVER (PARTITION BY x.CheckNumber, x.tipo)
                             ELSE x.TotalTxn / SUM(x.TotalTxn) OVER (PARTITION BY x.CheckNumber, x.tipo)
                        END
                    ELSE 0
               END AS propina
        FROM (
            SELECT st.CheckNumber, st.SysDate,
                   ISNULL(st.TaxableAmount, 0) AS TaxableAmount,
                   ISNULL(st.TotalTax, 0)      AS TotalTax,
                   ISNULL(st.TotalTxn, 0)      AS TotalTxn,
                   ISNULL(st.PropinaCheck, 0)  AS PropinaCheck,
                   LTRIM(RTRIM(st.DocTypeId))  AS tipo
            FROM #stg_gt st
        ) x
        WHERE x.tipo IN ('1', '10')
    ) g
    CROSS APPLY (SELECT CASE WHEN g.tipo = '10' THEN -1 ELSE 1 END AS signo) s
    CROSS APPLY (SELECT CASE WHEN g.TotalTxn = 0 THEN 1
                             ELSE (g.TotalTxn - g.propina) / g.TotalTxn END AS factor) f;
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- SV: 01 y 03 suman, 05 (anulación) ya viene negativo. VentaNeta = venta sin IVA y sin propina.
-- Lee #stg_sv (KIO). Categoría: la pone vta.rvd_CategorizarPorProducto.
CREATE OR ALTER PROCEDURE vta.rvd_DocumentosSV
AS
BEGIN
    SET NOCOUNT ON;

    INSERT INTO #documentos (
        categoria, es_reembolso, cuenta_venta,
        venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento, check_number)
    SELECT CAST(NULL AS VARCHAR(20)),  -- categoría: la pone vta.rvd_CategorizarPorProducto
           CASE WHEN x.tipo = '05' THEN 1 ELSE 0 END,
           CASE WHEN x.tipo IN ('01', '03') THEN 1 ELSE 0 END,
           x.VentaNeta,
           x.VentaTotal - x.TenderTip - x.VentaNeta,
           x.VentaTotal - x.TenderTip,
           x.TenderTip,
           CASE WHEN x.tipo = '05' THEN -x.VentaNeta ELSE 0 END,
           x.SysDate,
           x.CheckNumber
    FROM (
        SELECT st.SysDate, st.CheckNumber,
               ISNULL(st.VentaNeta, 0)    AS VentaNeta,
               ISNULL(st.VentaTotal, 0)   AS VentaTotal,
               ISNULL(st.TenderTip, 0)    AS TenderTip,
               LTRIM(RTRIM(st.DocTypeId)) AS tipo
        FROM #stg_sv st
    ) x
    WHERE x.tipo IN ('01', '03', '05');
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- Formato Aloha (GNDSALE): un documento por check. Venta = TYPE 52 sin TYPEID 74 (propina).
-- Lee #stg_gnd (KIO de Dallas). Hora de cierre 0 = check sin cierre: va al bloque actual.
-- @hora_dallas = 1 convierte la hora de cierre de Dallas (Central, con horario de verano) a Guatemala.
-- Categoría: la pone vta.rvd_CategorizarPorProducto.
CREATE OR ALTER PROCEDURE vta.rvd_DocumentosGndsale
    @fecha       DATE,
    @hora_dallas BIT
AS
BEGIN
    SET NOCOUNT ON;

    INSERT INTO #documentos (
        categoria, es_reembolso, cuenta_venta,
        venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento, check_number)
    SELECT CAST(NULL AS VARCHAR(20)), 0, 1, k.venta, 0, k.venta, 0, 0, m.momento, k.CheckNumber
    FROM (
        SELECT CheckNumber,
               SUM(CASE WHEN Tipo = 52 AND ISNULL(TypeId, 0) <> 74 THEN ISNULL(Amount, 0) ELSE 0 END) AS venta,
               MAX(CloseHour) AS hora,
               MAX(CloseMin)  AS minuto
        FROM #stg_gnd
        GROUP BY CheckNumber
        HAVING SUM(CASE WHEN Tipo = 52 THEN 1 ELSE 0 END) > 0
    ) k
    CROSS APPLY (
        SELECT CASE WHEN k.hora BETWEEN 1 AND 23 THEN
                        DATEADD(MINUTE, k.hora * 60 + ISNULL(k.minuto, 0), CAST(@fecha AS DATETIME2(0)))
               END AS local_tienda
    ) l
    CROSS APPLY (
        SELECT CAST(CASE WHEN @hora_dallas = 1
                         THEN CAST(l.local_tienda AT TIME ZONE 'Central Standard Time'
                                   AT TIME ZONE 'Central America Standard Time' AS DATETIME2(0))
                         ELSE l.local_tienda
                    END AS DATETIME) AS momento
    ) m;
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- ─── 2. Reparto de cada documento con la mezcla de su check ─────────────────────────
-- Interno. Lee #documentos, #mezcla_check (check_number, categoria, proporcion: puede venir vacía) y
-- #mezcla_categoria (categoria, proporcion: la del día, para los documentos cuyo check no tiene mezcla);
-- las arma vta.rvd_CategorizarPorProducto. Reemplaza #documentos: cada documento queda en una fila por
-- categoría de su mezcla. Las categorías menores llevan su parte redondeada a 2 decimales y la mayor (de
-- ese documento) se queda lo que falta y los conteos. Si algo no cuadra, lanza error y #documentos queda
-- como estaba.
CREATE OR ALTER PROCEDURE vta.rvd_RepartirDocumentosPorMezcla
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF EXISTS (SELECT 1 FROM #mezcla_categoria
               WHERE categoria NOT IN ('panaderia', 'restaurante', 'otros')
                  OR proporcion IS NULL OR proporcion <= 0 OR proporcion > 1)
       OR (EXISTS (SELECT 1 FROM #mezcla_categoria)
           AND ABS((SELECT SUM(proporcion) FROM #mezcla_categoria) - 1) > 0.000001)
       OR EXISTS (SELECT 1 FROM #mezcla_check
                  WHERE categoria NOT IN ('panaderia', 'restaurante', 'otros')
                     OR proporcion IS NULL OR proporcion <= 0 OR proporcion > 1)
       OR EXISTS (SELECT 1 FROM #mezcla_check
                  GROUP BY check_number
                  HAVING ABS(SUM(proporcion) - 1) > 0.000001)
        THROW 50012, 'Mezcla inválida (categoría desconocida o proporciones que no suman 1): no se reparte.', 1;

    SELECT IDENTITY(INT, 1, 1) AS id,
           check_number, es_reembolso, cuenta_venta,
           venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva,
           momento
    INTO #rpm_documento
    FROM #documentos;

    -- Mezcla de cada documento: la de su check; si su check no tiene, la del día.
    SELECT d.id, m.categoria, m.proporcion
    INTO #rpm_mezcla
    FROM #rpm_documento d
    JOIN #mezcla_check m ON m.check_number = d.check_number
    UNION ALL
    SELECT d.id, m.categoria, m.proporcion
    FROM #rpm_documento d
    CROSS JOIN #mezcla_categoria m
    WHERE NOT EXISTS (SELECT 1 FROM #mezcla_check mc WHERE mc.check_number = d.check_number);

    IF EXISTS (SELECT 1 FROM #rpm_documento d WHERE NOT EXISTS (SELECT 1 FROM #rpm_mezcla m WHERE m.id = d.id))
        THROW 50011, 'Hay documentos sin mezcla (ni la de su check ni la del día): no se reparte.', 1;

    WITH mezcla AS (
        SELECT id, categoria, proporcion,
               CASE WHEN ROW_NUMBER() OVER (PARTITION BY id ORDER BY proporcion DESC, categoria) = 1
                    THEN 1 ELSE 0 END AS es_mayor
        FROM #rpm_mezcla
    ),
    parte AS (
        SELECT d.id, d.check_number, m.categoria, m.es_mayor,
               d.es_reembolso, d.cuenta_venta, d.momento,
               d.venta_sin_iva, d.iva, d.venta_con_iva, d.propina, d.reembolso_sin_iva,
               ROUND(d.venta_sin_iva     * m.proporcion, 2) AS r_venta_sin_iva,
               ROUND(d.iva               * m.proporcion, 2) AS r_iva,
               ROUND(d.venta_con_iva     * m.proporcion, 2) AS r_venta_con_iva,
               ROUND(d.propina           * m.proporcion, 2) AS r_propina,
               ROUND(d.reembolso_sin_iva * m.proporcion, 2) AS r_reembolso_sin_iva
        FROM #rpm_documento d
        JOIN mezcla m ON m.id = d.id
    ),
    menores AS (
        -- Lo que se llevan las categorías menores de cada documento.
        SELECT p.*,
               SUM(CASE WHEN p.es_mayor = 0 THEN p.r_venta_sin_iva     ELSE 0 END) OVER (PARTITION BY p.id) AS m_venta_sin_iva,
               SUM(CASE WHEN p.es_mayor = 0 THEN p.r_iva               ELSE 0 END) OVER (PARTITION BY p.id) AS m_iva,
               SUM(CASE WHEN p.es_mayor = 0 THEN p.r_venta_con_iva     ELSE 0 END) OVER (PARTITION BY p.id) AS m_venta_con_iva,
               SUM(CASE WHEN p.es_mayor = 0 THEN p.r_propina           ELSE 0 END) OVER (PARTITION BY p.id) AS m_propina,
               SUM(CASE WHEN p.es_mayor = 0 THEN p.r_reembolso_sin_iva ELSE 0 END) OVER (PARTITION BY p.id) AS m_reembolso_sin_iva
        FROM parte p
    )
    SELECT categoria, check_number,
           CASE WHEN es_mayor = 1 THEN es_reembolso ELSE 0 END AS es_reembolso,
           CASE WHEN es_mayor = 1 THEN cuenta_venta ELSE 0 END AS cuenta_venta,
           CAST(CASE WHEN es_mayor = 1 THEN venta_sin_iva     - m_venta_sin_iva     ELSE r_venta_sin_iva     END AS DECIMAL(18, 6)) AS venta_sin_iva,
           CAST(CASE WHEN es_mayor = 1 THEN iva               - m_iva               ELSE r_iva               END AS DECIMAL(18, 6)) AS iva,
           CAST(CASE WHEN es_mayor = 1 THEN venta_con_iva     - m_venta_con_iva     ELSE r_venta_con_iva     END AS DECIMAL(18, 6)) AS venta_con_iva,
           CAST(CASE WHEN es_mayor = 1 THEN propina           - m_propina           ELSE r_propina           END AS DECIMAL(18, 6)) AS propina,
           CAST(CASE WHEN es_mayor = 1 THEN reembolso_sin_iva - m_reembolso_sin_iva ELSE r_reembolso_sin_iva END AS DECIMAL(18, 6)) AS reembolso_sin_iva,
           momento
    INTO #rpm_reparto
    FROM menores;

    -- Control: mismos totales y mismos conteos que los documentos originales.
    IF EXISTS (
        SELECT 1
        FROM (SELECT COUNT(*) AS documentos, SUM(es_reembolso) AS reembolsos, SUM(cuenta_venta) AS ventas,
                     SUM(venta_sin_iva) AS venta_sin_iva, SUM(iva) AS iva, SUM(venta_con_iva) AS venta_con_iva,
                     SUM(propina) AS propina, SUM(reembolso_sin_iva) AS reembolso_sin_iva
              FROM #rpm_documento) a
        CROSS JOIN (SELECT COUNT(*) AS filas, SUM(es_reembolso) AS reembolsos, SUM(cuenta_venta) AS ventas,
                           SUM(venta_sin_iva) AS venta_sin_iva, SUM(iva) AS iva, SUM(venta_con_iva) AS venta_con_iva,
                           SUM(propina) AS propina, SUM(reembolso_sin_iva) AS reembolso_sin_iva
                    FROM #rpm_reparto) b
        CROSS JOIN (SELECT COUNT(*) AS filas FROM #rpm_mezcla) m
        WHERE b.filas <> m.filas
           OR b.reembolsos <> a.reembolsos
           OR b.ventas <> a.ventas
           OR ABS(b.venta_sin_iva - a.venta_sin_iva) > 0.000001
           OR ABS(b.iva - a.iva) > 0.000001
           OR ABS(b.venta_con_iva - a.venta_con_iva) > 0.000001
           OR ABS(b.propina - a.propina) > 0.000001
           OR ABS(b.reembolso_sin_iva - a.reembolso_sin_iva) > 0.000001
    )
        THROW 50013, 'El reparto por categoría no conserva los totales: no se graba.', 1;

    DECLARE @abrir_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;

    IF @abrir_tran = 1 BEGIN TRAN;
        DELETE FROM #documentos;

        INSERT INTO #documentos (
            categoria, es_reembolso, cuenta_venta,
            venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento, check_number)
        SELECT categoria, es_reembolso, cuenta_venta,
               venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento, check_number
        FROM #rpm_reparto;
    IF @abrir_tran = 1 COMMIT;
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- ─── 3. Categoría por producto de cada check, para una tienda y día ─────────────────
-- Interno: lo llama vta.rvd_ImportarVentaRanking (o una carga de histórico) con #documentos ya lleno
-- (con check_number).
--   1. Lee la venta del día por check y producto: @origen 'kio' = GNDITEM de la tienda (SP del 06);
--      'aloha' = GNDITEM central ([ALOHA], completo para días pasados).
--   2. Toma SOLO los checks facturados (los de #documentos) y arma:
--      - la mezcla de cada check (#mezcla_check), con el signo del check (reembolso en negativo);
--      - la mezcla del día de esos checks (#mezcla_categoria), para las facturas sin productos en su check.
--      Sin propina (999323); producto que no está en la tabla → otros; categoría con venta ≤ 0 no recibe.
--   3. Guarda la mezcla del día (salvo con @guardar = 0, la simulación).
--   4. Si no hubo mezcla en esta lectura, usa la última guardada del día para todas las facturas. Si
--      tampoco hay: error, y quien llama no graba la tienda (la importación la deja en ERROR).
--   5. Reparte #documentos (vta.rvd_RepartirDocumentosPorMezcla). Si no cuadra: error.
CREATE OR ALTER PROCEDURE vta.rvd_CategorizarPorProducto
    @fecha                 CHAR(8),                       -- YYYYMMDD, como lo recibe la importación
    @tienda                INT,                           -- código Aloha (= rvd_codigo_tie)
    @codigo_neg            INT,                           -- 1 GT, 2 SV, 3 USA: tabla de productos de ese negocio
    @origen                VARCHAR(10)   = 'kio',         -- kio (job) · aloha (cargas de histórico)
    @ip                    NVARCHAR(128) = NULL,          -- ip\SQLEXPRESS de la tienda; obligatorio con origen kio
    @guardar               BIT           = 1,             -- 0 = simulación: no graba la mezcla
    @resultado             NVARCHAR(400) = NULL OUTPUT,   -- NULL = mezcla de esta lectura; si no, por qué se usó la guardada
    @documentos_mezcla_dia INT           = NULL OUTPUT    -- facturas repartidas con la mezcla del día (su check sin productos)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @origen NOT IN ('kio', 'aloha') OR (@origen = 'kio' AND @ip IS NULL)
        THROW 50014, 'vta.rvd_CategorizarPorProducto: @origen debe ser kio (con @ip) o aloha.', 1;

    DECLARE @fecha_dia DATE = CONVERT(DATE, @fecha, 112);
    DECLARE @sql NVARCHAR(MAX), @sqlKio NVARCHAR(MAX);
    DECLARE @motivo NVARCHAR(300) = NULL, @error NVARCHAR(400), @total DECIMAL(18, 4);
    SELECT @resultado = NULL, @documentos_mezcla_dia = NULL;

    CREATE TABLE #venta_item (
        check_number INT            NULL,
        item         INT            NULL,
        monto        DECIMAL(18, 4) NULL
    );
    CREATE TABLE #venta_check (
        check_number       INT            NOT NULL,
        categoria          VARCHAR(20)    NOT NULL,
        monto              DECIMAL(18, 4) NOT NULL,
        monto_sin_catalogo DECIMAL(18, 4) NOT NULL,
        PRIMARY KEY (check_number, categoria)
    );
    CREATE TABLE #mezcla_check (
        check_number INT             NOT NULL,
        categoria    VARCHAR(20)     NOT NULL,
        proporcion   DECIMAL(20, 18) NOT NULL,
        PRIMARY KEY (check_number, categoria)
    );
    CREATE TABLE #mezcla_categoria (
        categoria          VARCHAR(20)     NOT NULL PRIMARY KEY,
        monto              DECIMAL(18, 4)  NOT NULL,
        monto_sin_catalogo DECIMAL(18, 4)  NOT NULL,
        proporcion         DECIMAL(20, 18) NULL
    );

    -- 1. Venta del día por check y producto.
    BEGIN TRY
        IF @origen = 'kio'
        BEGIN
            -- Mismo camino que los SP de venta: OPENQUERY a KIO.
            SET @sqlKio = N'EXEC [sm_pos].[dbo].[SP_ObtenerVentaItemCheckRanking] ''''' + @ip + N''''', ''''' + @fecha + N'''''
                WITH RESULT SETS ((
                    [Check] int, [Item] int, [Monto] decimal(18, 4)
                ))';
            SET @sql = N'INSERT INTO #venta_item (check_number, item, monto) SELECT * FROM OPENQUERY([10.138.58.142], ''' + @sqlKio + N''');';
            EXEC sp_executesql @sql;
        END
        ELSE
            INSERT INTO #venta_item (check_number, item, monto)
            SELECT TRY_CAST(g.[CHECK] AS INT), TRY_CAST(g.ITEM AS INT), SUM(TRY_CAST(g.DISCPRIC AS DECIMAL(18, 4)))
            FROM [ALOHA].[dbo].[GNDITEM] g
            WHERE g.LC_DOB  = @fecha_dia
              AND g.LC_UNIT = @tienda
            GROUP BY TRY_CAST(g.[CHECK] AS INT), TRY_CAST(g.ITEM AS INT);
    END TRY
    BEGIN CATCH
        -- Dentro de una transacción de quien llama (una carga de histórico): que la maneje quien llama.
        IF XACT_STATE() <> 0 THROW;
        DELETE FROM #venta_item;
        SET @motivo = LEFT(N'no se leyó la venta por producto (' + @origen + N'): ' + ERROR_MESSAGE(), 300);
    END CATCH;

    -- 2. Venta por check y categoría, solo de los checks facturados; mezcla de cada check y del día.
    IF @motivo IS NULL
    BEGIN
        INSERT INTO #venta_check (check_number, categoria, monto, monto_sin_catalogo)
        SELECT v.check_number, c.categoria,
               SUM(v.monto),
               SUM(CASE WHEN p.pca_codigo_item IS NULL THEN v.monto ELSE 0 END)
        FROM #venta_item v
        LEFT JOIN vta.rvt_pca_producto_categoria p
               ON p.pca_codigo_neg  = @codigo_neg
              AND p.pca_codigo_item = v.item
        CROSS APPLY (SELECT ISNULL(p.pca_categoria, 'otros') AS categoria) c
        WHERE v.monto IS NOT NULL
          AND v.check_number IS NOT NULL
          AND (v.item IS NULL OR v.item <> 999323)  -- propina (GT)
          AND EXISTS (SELECT 1 FROM #documentos d WHERE d.check_number = v.check_number)
        GROUP BY v.check_number, c.categoria;

        -- Mezcla de cada check con el signo del check: un check de reembolso (productos en negativo) se
        -- reparte con sus categorías en valor absoluto. Categorías con venta ≤ 0 (con ese signo) no reciben.
        WITH con_signo AS (
            SELECT check_number, categoria,
                   CAST(monto * SIGN(SUM(monto) OVER (PARTITION BY check_number)) AS DECIMAL(18, 4)) AS monto_signo
            FROM #venta_check
        ),
        positivas AS (
            SELECT check_number, categoria, monto_signo,
                   CAST(SUM(monto_signo) OVER (PARTITION BY check_number) AS DECIMAL(18, 4)) AS total_signo
            FROM con_signo
            WHERE monto_signo > 0
        )
        INSERT INTO #mezcla_check (check_number, categoria, proporcion)
        SELECT check_number, categoria, CAST(monto_signo / total_signo AS DECIMAL(20, 18))
        FROM positivas;

        -- Mezcla del día de los checks facturados (para las facturas cuyo check no trajo productos).
        INSERT INTO #mezcla_categoria (categoria, monto, monto_sin_catalogo)
        SELECT categoria, SUM(monto), SUM(monto_sin_catalogo)
        FROM #venta_check
        GROUP BY categoria
        HAVING SUM(monto) > 0;

        SET @total = (SELECT SUM(monto) FROM #mezcla_categoria);

        IF @total > 0
            UPDATE #mezcla_categoria SET proporcion = monto / @total;
        ELSE
        BEGIN
            DELETE FROM #mezcla_categoria;
            DELETE FROM #mezcla_check;
            SET @motivo = N'el GNDITEM (' + @origen + N') no tiene venta por producto de los checks facturados';
        END;
    END;

    -- 3. Guardar la mezcla del día.
    IF @motivo IS NULL AND @guardar = 1
    BEGIN
        BEGIN TRAN;
            DELETE FROM vta.rvt_mcp_mezcla_categoria_producto
            WHERE mcp_fecha = @fecha_dia AND mcp_codigo_tie = @tienda;

            INSERT INTO vta.rvt_mcp_mezcla_categoria_producto (
                mcp_fecha, mcp_codigo_tie, mcp_categoria, mcp_monto, mcp_monto_sin_catalogo,
                mcp_proporcion, mcp_origen, mcp_actualizado_en)
            SELECT @fecha_dia, @tienda, categoria, monto, monto_sin_catalogo,
                   proporcion, @origen, SYSDATETIME()
            FROM #mezcla_categoria;
        COMMIT;
    END;

    -- 4. Sin mezcla en esta lectura: la última guardada del día, para todas las facturas. Si no hay, no se
    --    graba la tienda.
    IF @motivo IS NOT NULL
    BEGIN
        INSERT INTO #mezcla_categoria (categoria, monto, monto_sin_catalogo, proporcion)
        SELECT mcp_categoria, mcp_monto, mcp_monto_sin_catalogo, mcp_proporcion
        FROM vta.rvt_mcp_mezcla_categoria_producto
        WHERE mcp_fecha = @fecha_dia AND mcp_codigo_tie = @tienda;

        IF NOT EXISTS (SELECT 1 FROM #mezcla_categoria)
        BEGIN
            SET @error = LEFT(N'Sin venta por producto del día, no se graba: ' + @motivo, 400);
            THROW 50015, @error, 1;
        END;

        SET @resultado = LEFT(N'Categoría con la última mezcla guardada del día: ' + @motivo, 400);
    END;

    -- Facturas que se reparten con la mezcla del día (su check no trajo productos).
    SET @documentos_mezcla_dia = (
        SELECT COUNT(*)
        FROM #documentos d
        WHERE NOT EXISTS (SELECT 1 FROM #mezcla_check m WHERE m.check_number = d.check_number));

    -- 5. Repartir cada documento.
    EXEC vta.rvd_RepartirDocumentosPorMezcla;
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- ─── 4. Importación única (03 + check en #documentos) ───────────────────────────────
-- Igual que la del 03. GT, SV y Dallas por KIO, solo tiendas con tie_importar_venta = 1.
--   @historico = 1: permite USA antes de la fecha de corte (GT/SV antes del corte: carga de histórico).
--   @simular   = 1: lee y categoriza, NO graba nada (ni resumen, ni mezcla, ni bitácora) y devuelve el
--                   resultado por tienda y la venta por categoría.
-- 07: #documentos lleva el check de cada factura. La simulación (facturas_mezcla_dia) y la bitácora dicen
--     cuántas facturas se repartieron con la mezcla del día porque su check no trajo productos.
CREATE OR ALTER PROCEDURE vta.rvd_ImportarVentaRanking
    @fecha           CHAR(8) = NULL,  -- YYYYMMDD; NULL = hoy
    @tienda_filtro   INT     = NULL,  -- código Aloha; NULL = todas
    @negocio_filtro  INT     = NULL,  -- 1 = GT, 2 = SV, 3 = USA; NULL = todos
    @reconstruir_dia BIT     = 0,     -- 1 = rehace todos los bloques del día
    @historico       BIT     = 0,
    @simular         BIT     = 0      -- 1 = no graba: devuelve la venta por categoría
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    -- Desde esta fecha GT y SV se leen por KIO. Antes salieron de FiscalInvoice (histórico cargado).
    DECLARE @fecha_corte_kio DATE = '2026-10-29';

    DECLARE @ejecucion DATETIME2(0) = SYSDATETIME();
    IF @fecha IS NULL
        SET @fecha = CONVERT(CHAR(8), GETDATE(), 112);
    DECLARE @fecha_dia DATE = CONVERT(DATE, @fecha, 112);

    -- Antes del corte, GT/SV de ese día salieron de FiscalInvoice: solo se tocan con @historico = 1.
    DECLARE @antes_del_corte BIT =
        CASE WHEN @historico = 0 AND @fecha_dia < @fecha_corte_kio THEN 1 ELSE 0 END;

    IF @antes_del_corte = 1 AND @negocio_filtro IN (1, 2)
        THROW 50001, 'La fecha es anterior a la fecha de corte KIO: para cargarla usar vta.rvd_CargarHistoricoFecha.', 1;

    DROP TABLE IF EXISTS #tiendas;
    CREATE TABLE #tiendas (
        id         INT IDENTITY(1, 1) PRIMARY KEY,
        tienda     INT           NOT NULL,
        ip         NVARCHAR(128) NOT NULL,
        codigo_neg INT           NOT NULL
    );

    INSERT INTO #tiendas (tienda, ip, codigo_neg)
    SELECT TRY_CONVERT(INT, t.tie_codigo_aloha), LTRIM(RTRIM(t.tie_ip)) + N'\SQLEXPRESS', t.tie_codigo_neg
    FROM [10.138.58.142].[sm_pos].[dbo].[aloha_tie_tienda] t WITH (NOLOCK)
    WHERE t.tie_ip IS NOT NULL AND LTRIM(RTRIM(t.tie_ip)) <> ''
      AND t.tie_estado = 1
      AND t.tie_importar_venta = 1
      AND t.tie_codigo_neg IN (1, 2, 3)
      AND TRY_CONVERT(INT, t.tie_codigo_aloha) IS NOT NULL
      AND (@antes_del_corte = 0 OR t.tie_codigo_neg = 3)
      AND (@negocio_filtro IS NULL OR t.tie_codigo_neg = @negocio_filtro)
      AND (@tienda_filtro IS NULL OR TRY_CONVERT(INT, t.tie_codigo_aloha) = @tienda_filtro);

    -- Lo que devuelve cada SP de KIO (mismo orden y tipos que su WITH RESULT SETS).
    CREATE TABLE #stg_gt (
        DocTypeId NVARCHAR(5), TermId INT, DateOfBusiness DATETIME, CheckNumber INT,
        TaxableAmount DECIMAL(18, 4), TotalTax DECIMAL(18, 4), TotalTxn DECIMAL(18, 4),
        PropinaCheck DECIMAL(18, 4), SysDate DATETIME, GUID NVARCHAR(50)
    );
    CREATE TABLE #stg_sv (
        DocTypeId NVARCHAR(5), TermId INT, DateOfBusiness DATETIME, CheckNumber INT,
        VentaNeta DECIMAL(18, 4), VentaTotal DECIMAL(18, 4), TenderTip DECIMAL(18, 4),
        SysDate DATETIME, GUID NVARCHAR(50), OriginalInvoiceNo NVARCHAR(50)
    );
    CREATE TABLE #stg_gnd (
        CheckNumber INT, Tipo INT, TypeId INT, TypeId2 INT, Amount DECIMAL(18, 4), CloseHour INT, CloseMin INT
    );

    -- Documentos normalizados, con signo ya aplicado. Los lee vta.rvd_GuardarDocumentos.
    CREATE TABLE #documentos (
        categoria         VARCHAR(20)    NULL,      -- la pone vta.rvd_CategorizarPorProducto
        es_reembolso      INT            NOT NULL,
        cuenta_venta      INT            NOT NULL,
        venta_sin_iva     DECIMAL(18, 6) NOT NULL,
        iva               DECIMAL(18, 6) NOT NULL,
        venta_con_iva     DECIMAL(18, 6) NOT NULL,
        propina           DECIMAL(18, 6) NOT NULL,
        reembolso_sin_iva DECIMAL(18, 6) NOT NULL,  -- en positivo
        momento           DATETIME       NULL,      -- a qué bloque pertenece si hay que reconstruirlo
        check_number      INT            NULL       -- check de Aloha de la factura (cruce con GNDITEM)
    );

    -- Solo con @simular = 1: resultado por tienda y venta por categoría.
    CREATE TABLE #simulacion (
        tienda          INT            NOT NULL,
        categoria       VARCHAR(20)    NOT NULL,
        venta_sin_iva   DECIMAL(18, 6) NOT NULL,
        venta_con_iva   DECIMAL(18, 6) NOT NULL,
        propina         DECIMAL(18, 6) NOT NULL,
        cantidad_ventas INT            NOT NULL
    );
    CREATE TABLE #simulacion_tienda (
        tienda              INT            NOT NULL,
        estado              VARCHAR(20)    NULL,
        documentos          INT            NOT NULL,
        facturas_mezcla_dia INT            NULL,
        segundos            DECIMAL(10, 3) NOT NULL,
        mensaje             NVARCHAR(4000) NULL
    );

    DECLARE @i INT = 1, @max INT = (SELECT MAX(id) FROM #tiendas);
    DECLARE @tienda INT, @ip NVARCHAR(128), @neg INT;
    DECLARE @sql NVARCHAR(MAX), @sqlKio NVARCHAR(MAX);
    DECLARE @t0 DATETIME2, @estado VARCHAR(20), @mensaje NVARCHAR(4000), @leidos INT, @mezcla_dia INT;
    DECLARE @guardar_mezcla BIT = CASE WHEN @simular = 1 THEN 0 ELSE 1 END;

    WHILE @i <= @max
    BEGIN
        SELECT @tienda = tienda, @ip = ip, @neg = codigo_neg FROM #tiendas WHERE id = @i;
        SELECT @t0 = SYSDATETIME(), @estado = NULL, @mensaje = NULL, @leidos = 0, @mezcla_dia = NULL;

        BEGIN TRY
            TRUNCATE TABLE #stg_gt;
            TRUNCATE TABLE #stg_sv;
            TRUNCATE TABLE #stg_gnd;
            TRUNCATE TABLE #documentos;

            IF @neg = 1
            BEGIN
                SET @sqlKio = N'EXEC [sm_pos].[dbo].[SP_ObtenerVentaRankingGT] ''''' + @ip + N''''', ''''' + @fecha + N'''''
                WITH RESULT SETS ((
                    [DocTypeId] nvarchar(5), [TermId] int, [DateOfBusiness] datetime, [CheckNumber] int,
                    [TaxableAmount] decimal(18, 4), [TotalTax] decimal(18, 4), [TotalTxn] decimal(18, 4),
                    [PropinaCheck] decimal(18, 4), [SysDate] datetime, [GUID] nvarchar(50)
                ))';
                SET @sql = N'INSERT INTO #stg_gt SELECT * FROM OPENQUERY([10.138.58.142], ''' + @sqlKio + N''');';
                EXEC sp_executesql @sql;
                EXEC vta.rvd_DocumentosGT;
            END
            ELSE IF @neg = 2
            BEGIN
                SET @sqlKio = N'EXEC [sm_pos].[dbo].[SP_ObtenerVentaRankingSV] ''''' + @ip + N''''', ''''' + @fecha + N'''''
                WITH RESULT SETS ((
                    [DocTypeId] nvarchar(5), [TermId] int, [DateOfBusiness] datetime, [CheckNumber] int,
                    [VentaNeta] decimal(18, 4), [VentaTotal] decimal(18, 4), [TenderTip] decimal(18, 4),
                    [SysDate] datetime, [GUID] nvarchar(50), [OriginalInvoiceNo] nvarchar(50)
                ))';
                SET @sql = N'INSERT INTO #stg_sv SELECT * FROM OPENQUERY([10.138.58.142], ''' + @sqlKio + N''');';
                EXEC sp_executesql @sql;
                EXEC vta.rvd_DocumentosSV;
            END
            ELSE
            BEGIN
                SET @sqlKio = N'EXEC [sm_pos].[dbo].[SP_ObtenerVentaRankingUS] ''''' + @ip + N''''', ''''' + @fecha + N'''''
                WITH RESULT SETS ((
                    [CheckNumber] int, [Tipo] int, [TypeId] int, [TypeId2] int,
                    [Amount] decimal(18, 4), [CloseHour] int, [CloseMin] int
                ))';
                SET @sql = N'INSERT INTO #stg_gnd SELECT * FROM OPENQUERY([10.138.58.142], ''' + @sqlKio + N''');';
                EXEC sp_executesql @sql;
                EXEC vta.rvd_DocumentosGndsale @fecha = @fecha_dia, @hora_dallas = 1;
            END;

            SET @leidos = (SELECT COUNT(*) FROM #documentos);

            -- Categoría por check. Sin venta por producto del día lanza error: la tienda queda en ERROR y no
            -- se graba. Si usó la mezcla guardada del día, @mensaje lo dice (queda en la bitácora).
            IF @leidos > 0
                EXEC vta.rvd_CategorizarPorProducto
                    @fecha = @fecha, @tienda = @tienda, @codigo_neg = @neg, @origen = 'kio', @ip = @ip,
                    @guardar = @guardar_mezcla, @resultado = @mensaje OUTPUT,
                    @documentos_mezcla_dia = @mezcla_dia OUTPUT;

            -- Facturas cuyo check no trajo productos (van con la mezcla del día): queda en la bitácora.
            IF @mensaje IS NULL AND @mezcla_dia > 0
                SET @mensaje = CONCAT(N'Facturas con la mezcla del día (su check sin productos): ', @mezcla_dia, N' de ', @leidos);

            IF @leidos = 0
                SET @estado = 'SIN_DATOS';  -- no se graba ni se borra: queda la última foto buena
            ELSE IF @simular = 1
            BEGIN
                INSERT INTO #simulacion (tienda, categoria, venta_sin_iva, venta_con_iva, propina, cantidad_ventas)
                SELECT @tienda, categoria, SUM(venta_sin_iva), SUM(venta_con_iva), SUM(propina), SUM(cuenta_venta)
                FROM #documentos
                GROUP BY categoria;
                SET @estado = 'SIMULADO';   -- no se graba
            END
            ELSE
            BEGIN
                EXEC vta.rvd_GuardarDocumentos @fecha = @fecha_dia, @tienda = @tienda, @reconstruir = @reconstruir_dia;
                SET @estado = 'OK';
            END;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK;
            SELECT @estado = 'ERROR', @mensaje = ERROR_MESSAGE();
        END CATCH;

        IF @simular = 1
            INSERT INTO #simulacion_tienda (tienda, estado, documentos, facturas_mezcla_dia, segundos, mensaje)
            VALUES (@tienda, @estado, @leidos, @mezcla_dia, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0, @mensaje);
        ELSE
            INSERT INTO vta.rvt_lik_log_importacion_kio (
                lik_ejecucion, lik_fecha_negocio, lik_codigo_tie, lik_estado,
                lik_documentos_leidos, lik_segundos, lik_mensaje)
            VALUES (
                @ejecucion, @fecha_dia, @tienda, @estado,
                @leidos, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0, @mensaje);

        SET @i += 1;
    END;

    IF @simular = 1
    BEGIN
        -- 1. Por tienda. SIMULADO = categorizada con esta lectura (mensaje: facturas con la mezcla del día,
        --    o que se usó la mezcla guardada). ERROR = con el 07 activo, esa tienda no se grabaría.
        SELECT s.tienda, s.estado, s.documentos, s.facturas_mezcla_dia, s.segundos, s.mensaje,
               CAST(SUM(x.venta_sin_iva) AS DECIMAL(18, 2)) AS simulado_venta_sin_iva,
               g.guardado_venta_sin_iva, g.guardado_ultimo_bloque
        FROM #simulacion_tienda s
        LEFT JOIN #simulacion x ON x.tienda = s.tienda
        OUTER APPLY (SELECT SUM(v.rvd_venta_sin_iva) AS guardado_venta_sin_iva,
                            MAX(v.rvd_bloque)        AS guardado_ultimo_bloque
                     FROM vta.vw_rvd_resumen_ultimo_bloque v
                     WHERE v.rvd_fecha = @fecha_dia AND v.rvd_codigo_tie = s.tienda) g
        GROUP BY s.tienda, s.estado, s.documentos, s.facturas_mezcla_dia, s.segundos, s.mensaje,
                 g.guardado_venta_sin_iva, g.guardado_ultimo_bloque
        ORDER BY s.tienda;

        -- 2. Venta por categoría de cada tienda simulada.
        SELECT tienda, categoria,
               CAST(venta_sin_iva AS DECIMAL(18, 2)) AS venta_sin_iva,
               CAST(100.0 * venta_sin_iva / NULLIF(SUM(venta_sin_iva) OVER (PARTITION BY tienda), 0) AS DECIMAL(9, 1)) AS pct,
               CAST(venta_con_iva AS DECIMAL(18, 2)) AS venta_con_iva,
               CAST(propina       AS DECIMAL(18, 2)) AS propina,
               cantidad_ventas
        FROM #simulacion
        ORDER BY tienda, categoria;
    END;
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- ─── 5. Prueba del reparto con datos de ejemplo (solo tablas temporales) ────────────
-- 4 documentos:
--   check 101 venta 100.00        → su check es 100% panadería
--   check 102 venta 33.333333     → su check es 75% restaurante / 25% otros
--   check 103 reembolso -10.00    → su check no trajo productos: mezcla del día
--   sin check venta 0.01          → mezcla del día
-- Mezcla del día: restaurante 54% / panadería 45.7% / otros 0.3%.
-- Esperado: prueba_reparto = OK. Venta sin IVA: panaderia 95.43, restaurante 19.613333, otros 8.30
-- (total 123.343333, igual que antes); ventas: 1 en panadería y 2 en restaurante; el reembolso en
-- restaurante.
DROP TABLE IF EXISTS #documentos, #mezcla_check, #mezcla_categoria, #prueba_antes;

CREATE TABLE #documentos (
    categoria         VARCHAR(20)    NULL,
    es_reembolso      INT            NOT NULL,
    cuenta_venta      INT            NOT NULL,
    venta_sin_iva     DECIMAL(18, 6) NOT NULL,
    iva               DECIMAL(18, 6) NOT NULL,
    venta_con_iva     DECIMAL(18, 6) NOT NULL,
    propina           DECIMAL(18, 6) NOT NULL,
    reembolso_sin_iva DECIMAL(18, 6) NOT NULL,
    momento           DATETIME       NULL,
    check_number      INT            NULL
);
CREATE TABLE #mezcla_check (
    check_number INT             NOT NULL,
    categoria    VARCHAR(20)     NOT NULL,
    proporcion   DECIMAL(20, 18) NOT NULL,
    PRIMARY KEY (check_number, categoria)
);
CREATE TABLE #mezcla_categoria (
    categoria          VARCHAR(20)     NOT NULL PRIMARY KEY,
    monto              DECIMAL(18, 4)  NOT NULL,
    monto_sin_catalogo DECIMAL(18, 4)  NOT NULL,
    proporcion         DECIMAL(20, 18) NULL
);

INSERT INTO #documentos (
    categoria, es_reembolso, cuenta_venta, venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento, check_number)
VALUES
    (NULL, 0, 1, 100.000000, 12.000000, 112.000000, 0.000000,  0.000000, '2026-12-22T08:00:00', 101),
    (NULL, 0, 1,  33.333333,  4.000000,  37.333333, 3.333333,  0.000000, '2026-12-22T09:15:00', 102),
    (NULL, 1, 0, -10.000000, -1.200000, -11.200000, 0.000000, 10.000000, '2026-12-22T10:00:00', 103),
    (NULL, 0, 1,   0.010000,  0.000000,   0.010000, 0.000000,  0.000000, NULL,                  NULL);

INSERT INTO #mezcla_check (check_number, categoria, proporcion) VALUES
    (101, 'panaderia',   1.00),
    (102, 'restaurante', 0.75),
    (102, 'otros',       0.25);

INSERT INTO #mezcla_categoria (categoria, monto, monto_sin_catalogo, proporcion) VALUES
    ('restaurante', 540.0000, 0.0000, 0.540),
    ('panaderia',   457.0000, 0.0000, 0.457),
    ('otros',         3.0000, 3.0000, 0.003);

SELECT COUNT(*) AS documentos, SUM(cuenta_venta) AS ventas, SUM(es_reembolso) AS reembolsos,
       SUM(venta_sin_iva) AS venta_sin_iva, SUM(iva) AS iva, SUM(venta_con_iva) AS venta_con_iva,
       SUM(propina) AS propina, SUM(reembolso_sin_iva) AS reembolso_sin_iva
INTO #prueba_antes
FROM #documentos;

EXEC vta.rvd_RepartirDocumentosPorMezcla;

SELECT CASE WHEN d.filas = 9
             AND d.sin_categoria = 0
             AND d.ventas = a.ventas AND d.reembolsos = a.reembolsos
             AND d.venta_sin_iva = a.venta_sin_iva AND d.iva = a.iva AND d.venta_con_iva = a.venta_con_iva
             AND d.propina = a.propina AND d.reembolso_sin_iva = a.reembolso_sin_iva
             AND d.pan_venta_sin_iva = 95.43 AND d.otros_venta_sin_iva = 8.30
             AND d.rest_venta_sin_iva = 19.613333
             AND d.pan_ventas = 1 AND d.rest_ventas = 2 AND d.rest_reembolsos = 1
             AND d.check_101_solo_panaderia = 1
             AND d.menores_con_mas_de_2_decimales = 0
            THEN 'OK' ELSE 'FALLA' END AS prueba_reparto,
       d.filas, d.sin_categoria, d.venta_sin_iva, a.venta_sin_iva AS venta_sin_iva_antes,
       d.pan_venta_sin_iva, d.otros_venta_sin_iva, d.rest_venta_sin_iva,
       d.pan_ventas, d.rest_ventas, d.rest_reembolsos, d.check_101_solo_panaderia, d.menores_con_mas_de_2_decimales
FROM #prueba_antes a
CROSS JOIN (
    SELECT COUNT(*) AS filas,
           SUM(CASE WHEN categoria IS NULL THEN 1 ELSE 0 END) AS sin_categoria,
           SUM(cuenta_venta) AS ventas, SUM(es_reembolso) AS reembolsos,
           SUM(venta_sin_iva) AS venta_sin_iva, SUM(iva) AS iva, SUM(venta_con_iva) AS venta_con_iva,
           SUM(propina) AS propina, SUM(reembolso_sin_iva) AS reembolso_sin_iva,
           SUM(CASE WHEN categoria = 'panaderia'   THEN venta_sin_iva ELSE 0 END) AS pan_venta_sin_iva,
           SUM(CASE WHEN categoria = 'otros'       THEN venta_sin_iva ELSE 0 END) AS otros_venta_sin_iva,
           SUM(CASE WHEN categoria = 'restaurante' THEN venta_sin_iva ELSE 0 END) AS rest_venta_sin_iva,
           SUM(CASE WHEN categoria = 'panaderia'   THEN cuenta_venta  ELSE 0 END) AS pan_ventas,
           SUM(CASE WHEN categoria = 'restaurante' THEN cuenta_venta  ELSE 0 END) AS rest_ventas,
           SUM(CASE WHEN categoria = 'restaurante' THEN es_reembolso  ELSE 0 END) AS rest_reembolsos,
           CASE WHEN SUM(CASE WHEN check_number = 101 THEN 1 ELSE 0 END) = 1
                 AND SUM(CASE WHEN check_number = 101 AND categoria = 'panaderia' THEN 1 ELSE 0 END) = 1
                THEN 1 ELSE 0 END AS check_101_solo_panaderia,
           -- La mayor de cada documento: panadería en el check 101, restaurante en los demás.
           SUM(CASE WHEN NOT (categoria = 'restaurante' OR check_number = 101)
                     AND (   venta_sin_iva <> ROUND(venta_sin_iva, 2) OR iva <> ROUND(iva, 2)
                          OR venta_con_iva <> ROUND(venta_con_iva, 2) OR propina <> ROUND(propina, 2)
                          OR reembolso_sin_iva <> ROUND(reembolso_sin_iva, 2))
                    THEN 1 ELSE 0 END) AS menores_con_mas_de_2_decimales
    FROM #documentos
) d;

DROP TABLE #documentos, #mezcla_check, #mezcla_categoria, #prueba_antes;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: todas las columnas en 1 (transaccion_abierta = 1) → COMMIT TRANSACTION;
SELECT
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosGT'))      LIKE N'%check_number%'
          AND OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosSV'))      LIKE N'%check_number%'
          AND OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosGndsale')) LIKE N'%check_number%'
         THEN 1 ELSE 0 END AS documentos_con_check,
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_RepartirDocumentosPorMezcla')) LIKE N'%#mezcla_check%'
         THEN 1 ELSE 0 END AS reparto_por_check,
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_CategorizarPorProducto')) LIKE N'%SP_ObtenerVentaItemCheckRanking%'
         THEN 1 ELSE 0 END AS categoria_por_check,
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_ImportarVentaRanking')) LIKE N'%@documentos_mezcla_dia%'
          AND OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_ImportarVentaRanking')) LIKE N'%check_number%'
         THEN 1 ELSE 0 END AS importacion_por_check,
    @@TRANCOUNT AS transaccion_abierta;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0

-- ─── Después del COMMIT ─────────────────────────────────────────────────────────────
-- 1. Simulación (no graba nada): una tienda por país, hoy hasta la hora. Devuelve dos resultados:
--    por tienda (estado, facturas_mezcla_dia, total simulado contra el último bloque grabado) y la venta
--    por categoría. facturas_mezcla_dia debería ser 0 o casi. Para un día completo: @fecha = 'YYYYMMDD'.
-- EXEC vta.rvd_ImportarVentaRanking @tienda_filtro = 134,    @negocio_filtro = 1, @simular = 1;
-- EXEC vta.rvd_ImportarVentaRanking @tienda_filtro = 503163, @negocio_filtro = 2, @simular = 1;
-- EXEC vta.rvd_ImportarVentaRanking @tienda_filtro = 1003,   @negocio_filtro = 3, @simular = 1;
--
-- 2. Seguimiento del job (después de una o dos corridas).
--    a) Tiendas en ERROR, con la mezcla guardada o con facturas sin productos en su check:
-- SELECT lik_codigo_tie, lik_estado, lik_mensaje, COUNT(*) AS corridas, MAX(lik_ejecucion) AS ultima
-- FROM vta.rvt_lik_log_importacion_kio
-- WHERE lik_fecha_negocio = CAST(GETDATE() AS DATE)
--   AND lik_ejecucion >= DATEADD(HOUR, -2, SYSDATETIME())
--   AND (lik_estado = 'ERROR' OR lik_mensaje LIKE N'Categoría%' OR lik_mensaje LIKE N'Facturas con%')
-- GROUP BY lik_codigo_tie, lik_estado, lik_mensaje
-- ORDER BY lik_codigo_tie;
--
--    b) Duración de cada corrida del job (comparar las de antes y después del COMMIT):
-- SELECT lik_ejecucion, COUNT(*) AS tiendas, SUM(lik_segundos) AS segundos_total, MAX(lik_segundos) AS tienda_mas_lenta
-- FROM vta.rvt_lik_log_importacion_kio
-- WHERE lik_ejecucion >= DATEADD(HOUR, -3, SYSDATETIME())
-- GROUP BY lik_ejecucion
-- ORDER BY lik_ejecucion DESC;
