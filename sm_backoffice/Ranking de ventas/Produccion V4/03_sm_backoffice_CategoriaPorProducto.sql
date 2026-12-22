-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE (Managed Instance), base sm_backoffice ███
-- 03 · Categoría por producto: reemplaza la categoría por caja
--
-- Qué cambia: la categoría de la venta deja de salir de la caja y sale de los productos vendidos.
-- Las reglas de la venta (documentos, montos, signos, propina, bloques) siguen iguales y el total por
-- tienda no cambia.
--   Antes: cada documento iba completo a la categoría de su caja (1-5 Panadería, 6-15 Restaurante,
--          resto Otros), con la función vta.rvd_CategoriaPorTerminal.
--   Ahora: la venta de la tienda se reparte entre Panadería, Restaurante y Otros según lo vendido por
--          producto en el día: GNDITEM de la tienda (SP del 02 en KIO) + tabla de productos del 01
--          (vta.rvt_pca_producto_categoria). Sin propina (ITEM 999323). Producto que no está en la tabla
--          → Otros.
--   Redondeo: cada parte va a 2 decimales y la categoría con más venta se queda el residuo, así la suma
--   de las partes es exactamente el documento. Los conteos (ventas y reembolsos) van completos a esa
--   categoría: la pantalla solo muestra montos por categoría.
--   Sin venta por producto en una corrida (KIO no responde o el GNDITEM viene vacío): se usa la última
--   mezcla guardada del día; si no hay, la tienda queda en ERROR y NO se graba (la siguiente corrida
--   reintenta y la pantalla sigue con el último total grabado). Igual si el reparto no conserva los totales.
--
-- Objetos:
--   1. vta.rvd_DocumentosGT / SV / Gndsale (cambian): dejan de asignar categoría (queda en NULL).
--   2. vta.rvd_CategoriaPorTerminal (se borra): ya nada la usa.
--   3. vta.rvt_mcp_mezcla_categoria_producto (tabla nueva): mezcla del día por tienda y categoría.
--   4. vta.rvd_RepartirDocumentosPorMezcla (SP nuevo, interno): reparte #documentos según la mezcla.
--   5. vta.rvd_CategorizarPorProducto (SP nuevo, interno): lee la venta por producto, arma y guarda la
--      mezcla y reparte. @origen = 'kio' (job, GNDITEM de la tienda) o 'aloha' (GNDITEM central, para
--      cargas de histórico como la del 05).
--   6. vta.rvd_ImportarVentaRanking (cambia): categoriza antes de grabar. Parámetro nuevo @simular = 1:
--      lee y reparte, NO graba nada y devuelve la venta por categoría. El job no cambia.
-- Los scripts de histórico ya corridos (V2/12 a V3/15) no se deben repetir tal cual: esperan la
-- categoría por caja. Una carga nueva de histórico debe llamar a vta.rvd_CategorizarPorProducto.
--
-- Cuándo se ve: desde el COMMIT el job graba por producto. Las categorías siguen ocultas en pantalla
-- mientras MOSTRAR_CATEGORIAS = false, pero una tienda en ERROR deja de actualizar su total: por eso
-- antes se revisa la prueba de cobertura del 02.
--
-- Cómo correrlo:
--   0. Antes: 01 confirmado en Azure, 02 confirmado en KIO y su prueba de cobertura revisada.
--   1. Justo después de que termine una corrida del job. Ventana NUEVA en sm_backoffice. Ejecutar completo:
--      corre en transacción y NO confirma solo.
--   2. Revisar: prueba_reparto = OK y el control final (todas las columnas en 1).
--   3. En LA MISMA ventana: COMMIT TRANSACTION; enseguida (mientras esté abierta, el job espera).
--   4. Simulación y seguimiento: abajo, comentados.
-- Siguiente paso: 04 (recategorizar los días ya guardados que se comparan en pantalla).
-- Volver atrás (emergencia): 99.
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
                               WHERE [name] = N''SP_ObtenerVentaItemRanking'') THEN 1 ELSE 0 END;',
        N'@existe BIT OUTPUT', @existe = @existe_sp_kio OUTPUT;
END TRY
BEGIN CATCH
    SET @existe_sp_kio = 0;
END CATCH;

DECLARE @def_importacion NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_ImportarVentaRanking'));
DECLARE @def_gt  NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosGT'));
DECLARE @def_sv  NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosSV'));
DECLARE @def_gnd NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosGndsale'));
DECLARE @productos_catalogo BIGINT =
    (SELECT SUM(p.rows) FROM sys.partitions p
     WHERE p.object_id = OBJECT_ID(N'vta.rvt_pca_producto_categoria') AND p.index_id IN (0, 1));

-- Además de los tres SP de documentos (que se cambian aquí), nadie más debe usar la función de caja.
DECLARE @otros_usos_caja NVARCHAR(4000) = (
    SELECT STRING_AGG(OBJECT_SCHEMA_NAME(m.object_id) + N'.' + OBJECT_NAME(m.object_id), N', ')
    FROM sys.sql_modules m
    WHERE m.definition LIKE N'%rvd_CategoriaPorTerminal%'
      AND m.object_id NOT IN (
          ISNULL(OBJECT_ID(N'vta.rvd_CategoriaPorTerminal'), 0),
          ISNULL(OBJECT_ID(N'vta.rvd_DocumentosGT'), 0),
          ISNULL(OBJECT_ID(N'vta.rvd_DocumentosSV'), 0),
          ISNULL(OBJECT_ID(N'vta.rvd_DocumentosGndsale'), 0)));

DECLARE @error NVARCHAR(4000) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN DB_NAME() <> N'sm_backoffice'
            THEN N'La ventana no está en la base sm_backoffice'
        WHEN ISNULL(@productos_catalogo, 0) = 0
            THEN N'La tabla de productos vta.rvt_pca_producto_categoria no existe o está vacía: correr y confirmar el 01'
        WHEN @existe_sp_kio = 0
            THEN N'No se encontró SP_ObtenerVentaItemRanking en KIO (correr y confirmar el 02) o KIO no responde'
        WHEN OBJECT_ID(N'vta.rvd_GuardarDocumentos', N'P') IS NULL
            THEN N'No existe vta.rvd_GuardarDocumentos (Produccion V2/10)'
        WHEN @def_gt IS NULL OR @def_sv IS NULL OR @def_gnd IS NULL
            THEN N'Faltan los SP de documentos (Produccion V2/08)'
        WHEN (@def_gt  NOT LIKE N'%rvd_CategoriaPorTerminal%' AND @def_gt  NOT LIKE N'%rvd_CategorizarPorProducto%')
          OR (@def_sv  NOT LIKE N'%rvd_CategoriaPorTerminal%' AND @def_sv  NOT LIKE N'%rvd_CategorizarPorProducto%')
          OR (@def_gnd NOT LIKE N'%rvd_CategoriaPorTerminal%' AND @def_gnd NOT LIKE N'%rvd_CategorizarPorProducto%')
            THEN N'La versión actual de los SP de documentos no es la de Produccion V2/08 (ni la de este script): revisarla antes de reemplazarla'
        WHEN @otros_usos_caja IS NOT NULL
            THEN N'Estos objetos todavía usan vta.rvd_CategoriaPorTerminal: ' + @otros_usos_caja
        WHEN @def_importacion IS NULL
            THEN N'No existe vta.rvd_ImportarVentaRanking'
        WHEN @def_importacion NOT LIKE N'%2026-10-29%'
          OR @def_importacion NOT LIKE N'%vta.rvd_GuardarDocumentos%'
          OR @def_importacion NOT LIKE N'%SP_ObtenerVentaRankingUS%'
            THEN N'La versión actual de vta.rvd_ImportarVentaRanking no es la de Produccion V2/10 (ni la de este script): revisarla antes de reemplazarla'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

-- ─── 1. Documentos sin categoría ────────────────────────────────────────────────────
-- Mismas reglas de venta que Produccion V2/08. Lo único que cambia: el documento entra con categoría
-- NULL y la pone vta.rvd_CategorizarPorProducto según los productos vendidos en el día.

-- GT: facturas (1 suma, 10 resta). Lee #stg_gt.
-- La propina viene por check: se reparte entre los documentos del mismo check y tipo según su TotalTxn.
-- En un reembolso (10) la propina viene negativa y sus montos en positivo: se usa su valor absoluto y el
-- signo lo aplica el reembolso, igual que Aloha. Factor = (TotalTxn - propina) / TotalTxn.
CREATE OR ALTER PROCEDURE vta.rvd_DocumentosGT
AS
BEGIN
    SET NOCOUNT ON;

    INSERT INTO #documentos
    SELECT CAST(NULL AS VARCHAR(20)),  -- categoría: la pone vta.rvd_CategorizarPorProducto
           CASE WHEN g.tipo = '10' THEN 1 ELSE 0 END,
           CASE WHEN g.tipo = '1'  THEN 1 ELSE 0 END,
           s.signo * g.TaxableAmount * f.factor,
           s.signo * g.TotalTax * f.factor,
           s.signo * (g.TotalTxn - g.propina),
           s.signo * g.propina,
           CASE WHEN g.tipo = '10' THEN g.TaxableAmount * f.factor ELSE 0 END,
           g.SysDate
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

    INSERT INTO #documentos
    SELECT CAST(NULL AS VARCHAR(20)),  -- categoría: la pone vta.rvd_CategorizarPorProducto
           CASE WHEN x.tipo = '05' THEN 1 ELSE 0 END,
           CASE WHEN x.tipo IN ('01', '03') THEN 1 ELSE 0 END,
           x.VentaNeta,
           x.VentaTotal - x.TenderTip - x.VentaNeta,
           x.VentaTotal - x.TenderTip,
           x.TenderTip,
           CASE WHEN x.tipo = '05' THEN -x.VentaNeta ELSE 0 END,
           x.SysDate
    FROM (
        SELECT st.SysDate,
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

    INSERT INTO #documentos
    SELECT CAST(NULL AS VARCHAR(20)), 0, 1, k.venta, 0, k.venta, 0, 0, m.momento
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

-- ─── 2. Quitar la categoría por caja ────────────────────────────────────────────────
DROP FUNCTION IF EXISTS vta.rvd_CategoriaPorTerminal;
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- ─── 3. Tabla de la mezcla del día ──────────────────────────────────────────────────
-- Una fila por día, tienda y categoría. La graba el job en cada corrida (origen kio), una carga de
-- histórico (origen aloha) y el 04 para los días ya guardados (origen aloha). Sirve para consultar y
-- como respaldo cuando una corrida no trae la venta por producto.
IF OBJECT_ID(N'vta.rvt_mcp_mezcla_categoria_producto', N'U') IS NULL
    CREATE TABLE vta.rvt_mcp_mezcla_categoria_producto (
        mcp_fecha              DATE            NOT NULL,
        mcp_codigo_tie         INT             NOT NULL,  -- código Aloha (= rvd_codigo_tie)
        mcp_categoria          VARCHAR(20)     NOT NULL,  -- misma llave que rvd_categoria
        mcp_monto              DECIMAL(18, 4)  NOT NULL,  -- venta del día de la categoría (SUM DISCPRIC, sin propina)
        mcp_monto_sin_catalogo DECIMAL(18, 4)  NOT NULL,  -- parte de mcp_monto de productos que no están en la tabla (van a otros)
        mcp_proporcion         DECIMAL(20, 18) NOT NULL,  -- mcp_monto / venta del día de la tienda
        mcp_origen             VARCHAR(10)     NOT NULL,  -- kio: GNDITEM de la tienda · aloha: GNDITEM central
        mcp_actualizado_en     DATETIME2(0)    NOT NULL,
        CONSTRAINT PK_rvt_mcp_mezcla_categoria_producto
            PRIMARY KEY (mcp_fecha, mcp_codigo_tie, mcp_categoria),
        CONSTRAINT CK_rvt_mcp_mezcla_categoria_producto_categoria
            CHECK (mcp_categoria IN ('panaderia', 'restaurante', 'otros')),
        CONSTRAINT CK_rvt_mcp_mezcla_categoria_producto_origen
            CHECK (mcp_origen IN ('kio', 'aloha'))
    );
GO

IF @@TRANCOUNT = 0
BEGIN
    RAISERROR(N'No hay transacción abierta: falló el paso anterior y se deshizo. No se ejecuta lo que sigue.', 16, 1);
    SET NOEXEC ON;
END;
GO

-- ─── 4. Reparto de los documentos según la mezcla ───────────────────────────────────
-- Interno. Lee #documentos y #mezcla_categoria (categoria, proporcion; la arma
-- vta.rvd_CategorizarPorProducto) y reemplaza #documentos: cada documento queda en una fila por
-- categoría de la mezcla. Las categorías menores llevan su parte redondeada a 2 decimales y la mayor se
-- queda lo que falta, así la suma de las partes es exactamente el documento. Los conteos (cuenta_venta,
-- es_reembolso) van completos a la mayor. Si algo no cuadra, lanza error y #documentos queda como estaba.
CREATE OR ALTER PROCEDURE vta.rvd_RepartirDocumentosPorMezcla
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF NOT EXISTS (SELECT 1 FROM #mezcla_categoria)
        THROW 50011, 'Mezcla vacía: no se reparte.', 1;

    IF EXISTS (SELECT 1 FROM #mezcla_categoria
               WHERE categoria NOT IN ('panaderia', 'restaurante', 'otros')
                  OR proporcion IS NULL OR proporcion <= 0 OR proporcion > 1)
       OR ABS((SELECT SUM(proporcion) FROM #mezcla_categoria) - 1) > 0.000001
        THROW 50012, 'Mezcla inválida (categoría desconocida o proporciones que no suman 1): no se reparte.', 1;

    -- Categoría con más venta: se queda el residuo del redondeo y los conteos.
    DECLARE @mayor VARCHAR(20) =
        (SELECT TOP (1) categoria FROM #mezcla_categoria ORDER BY proporcion DESC, categoria);

    SELECT IDENTITY(INT, 1, 1) AS id,
           es_reembolso, cuenta_venta,
           venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva,
           momento
    INTO #rpm_documento
    FROM #documentos;

    WITH parte AS (
        SELECT d.id, m.categoria,
               CASE WHEN m.categoria = @mayor THEN 1 ELSE 0 END AS es_mayor,
               d.es_reembolso, d.cuenta_venta, d.momento,
               d.venta_sin_iva, d.iva, d.venta_con_iva, d.propina, d.reembolso_sin_iva,
               ROUND(d.venta_sin_iva     * m.proporcion, 2) AS r_venta_sin_iva,
               ROUND(d.iva               * m.proporcion, 2) AS r_iva,
               ROUND(d.venta_con_iva     * m.proporcion, 2) AS r_venta_con_iva,
               ROUND(d.propina           * m.proporcion, 2) AS r_propina,
               ROUND(d.reembolso_sin_iva * m.proporcion, 2) AS r_reembolso_sin_iva
        FROM #rpm_documento d
        CROSS JOIN #mezcla_categoria m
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
    SELECT categoria,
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
        CROSS JOIN (SELECT COUNT(*) AS categorias FROM #mezcla_categoria) m
        WHERE b.filas <> a.documentos * m.categorias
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
            venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento)
        SELECT categoria, es_reembolso, cuenta_venta,
               venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento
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

-- ─── 5. Categoría por producto de una tienda y día ──────────────────────────────────
-- Interno: lo llama vta.rvd_ImportarVentaRanking (o una carga de histórico) con #documentos ya lleno.
--   1. Lee la venta del día por producto: @origen 'kio' = GNDITEM de la tienda (SP del 02);
--      'aloha' = GNDITEM central ([ALOHA], completo para días pasados).
--   2. Arma la mezcla con la tabla de productos del negocio: sin propina (999323); producto que no está
--      en la tabla → otros; una categoría con venta neta ≤ 0 no recibe venta.
--   3. Guarda la mezcla (salvo con @guardar = 0, la simulación).
--   4. Si no hubo mezcla en esta lectura, usa la última guardada del día. Si tampoco hay: error, y quien
--      llama no graba la tienda (la importación la deja en ERROR).
--   5. Reparte #documentos (vta.rvd_RepartirDocumentosPorMezcla). Si no cuadra: error.
CREATE OR ALTER PROCEDURE vta.rvd_CategorizarPorProducto
    @fecha      CHAR(8),                       -- YYYYMMDD, como lo recibe la importación
    @tienda     INT,                           -- código Aloha (= rvd_codigo_tie)
    @codigo_neg INT,                           -- 1 GT, 2 SV, 3 USA: tabla de productos de ese negocio
    @origen     VARCHAR(10)   = 'kio',         -- kio (job) · aloha (cargas de histórico)
    @ip         NVARCHAR(128) = NULL,          -- ip\SQLEXPRESS de la tienda; obligatorio con origen kio
    @guardar    BIT           = 1,             -- 0 = simulación: no graba la mezcla
    @resultado  NVARCHAR(400) = NULL OUTPUT    -- NULL = mezcla de esta lectura; si no, por qué se usó la guardada
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @origen NOT IN ('kio', 'aloha') OR (@origen = 'kio' AND @ip IS NULL)
        THROW 50014, 'vta.rvd_CategorizarPorProducto: @origen debe ser kio (con @ip) o aloha.', 1;

    DECLARE @fecha_dia DATE = CONVERT(DATE, @fecha, 112);
    DECLARE @sql NVARCHAR(MAX), @sqlKio NVARCHAR(MAX);
    DECLARE @motivo NVARCHAR(300) = NULL, @error NVARCHAR(400), @total DECIMAL(18, 4);
    SET @resultado = NULL;

    CREATE TABLE #venta_item (
        item  INT            NULL,
        monto DECIMAL(18, 4) NULL
    );
    CREATE TABLE #mezcla_categoria (
        categoria          VARCHAR(20)     NOT NULL PRIMARY KEY,
        monto              DECIMAL(18, 4)  NOT NULL,
        monto_sin_catalogo DECIMAL(18, 4)  NOT NULL,
        proporcion         DECIMAL(20, 18) NULL
    );

    -- 1. Venta del día por producto.
    BEGIN TRY
        IF @origen = 'kio'
        BEGIN
            -- Mismo camino que los SP de venta: OPENQUERY a KIO.
            SET @sqlKio = N'EXEC [sm_pos].[dbo].[SP_ObtenerVentaItemRanking] ''''' + @ip + N''''', ''''' + @fecha + N'''''
                WITH RESULT SETS ((
                    [Item] int, [Monto] decimal(18, 4)
                ))';
            SET @sql = N'INSERT INTO #venta_item (item, monto) SELECT * FROM OPENQUERY([10.138.58.142], ''' + @sqlKio + N''');';
            EXEC sp_executesql @sql;
        END
        ELSE
            INSERT INTO #venta_item (item, monto)
            SELECT TRY_CAST(g.ITEM AS INT), SUM(TRY_CAST(g.DISCPRIC AS DECIMAL(18, 4)))
            FROM [ALOHA].[dbo].[GNDITEM] g
            WHERE g.LC_DOB  = @fecha_dia
              AND g.LC_UNIT = @tienda
            GROUP BY TRY_CAST(g.ITEM AS INT);
    END TRY
    BEGIN CATCH
        -- Dentro de una transacción de quien llama (una carga de histórico): que la maneje quien llama.
        IF XACT_STATE() <> 0 THROW;
        DELETE FROM #venta_item;
        SET @motivo = LEFT(N'no se leyó la venta por producto (' + @origen + N'): ' + ERROR_MESSAGE(), 300);
    END CATCH;

    -- 2. Mezcla del día.
    IF @motivo IS NULL
    BEGIN
        INSERT INTO #mezcla_categoria (categoria, monto, monto_sin_catalogo)
        SELECT c.categoria,
               SUM(v.monto),
               SUM(CASE WHEN p.pca_codigo_item IS NULL THEN v.monto ELSE 0 END)
        FROM #venta_item v
        LEFT JOIN vta.rvt_pca_producto_categoria p
               ON p.pca_codigo_neg  = @codigo_neg
              AND p.pca_codigo_item = v.item
        CROSS APPLY (SELECT ISNULL(p.pca_categoria, 'otros') AS categoria) c
        WHERE v.monto IS NOT NULL
          AND (v.item IS NULL OR v.item <> 999323)  -- propina (GT)
        GROUP BY c.categoria
        HAVING SUM(v.monto) > 0;

        SET @total = (SELECT SUM(monto) FROM #mezcla_categoria);

        IF @total > 0
            UPDATE #mezcla_categoria SET proporcion = monto / @total;
        ELSE
        BEGIN
            DELETE FROM #mezcla_categoria;
            SET @motivo = N'el GNDITEM (' + @origen + N') no tiene venta por producto del día';
        END;
    END;

    -- 3. Guardar la mezcla.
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

    -- 4. Sin mezcla en esta lectura: la última guardada del día. Si no hay, no se graba la tienda.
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

-- ─── 6. Importación única (Produccion V2/10 + categoría por producto) ───────────────
-- Igual que la del V2/10. GT, SV y Dallas por KIO, solo tiendas con tie_importar_venta = 1.
--   @historico = 1: permite USA antes de la fecha de corte (GT/SV antes del corte: carga de histórico).
--   @simular   = 1: (V4) lee y categoriza, NO graba nada (ni resumen, ni mezcla, ni bitácora) y devuelve
--                   el resultado por tienda y la venta por categoría.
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
        momento           DATETIME       NULL       -- a qué bloque pertenece si hay que reconstruirlo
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
        tienda     INT            NOT NULL,
        estado     VARCHAR(20)    NULL,
        documentos INT            NOT NULL,
        segundos   DECIMAL(10, 3) NOT NULL,
        mensaje    NVARCHAR(4000) NULL
    );

    DECLARE @i INT = 1, @max INT = (SELECT MAX(id) FROM #tiendas);
    DECLARE @tienda INT, @ip NVARCHAR(128), @neg INT;
    DECLARE @sql NVARCHAR(MAX), @sqlKio NVARCHAR(MAX);
    DECLARE @t0 DATETIME2, @estado VARCHAR(20), @mensaje NVARCHAR(4000), @leidos INT;
    DECLARE @guardar_mezcla BIT = CASE WHEN @simular = 1 THEN 0 ELSE 1 END;

    WHILE @i <= @max
    BEGIN
        SELECT @tienda = tienda, @ip = ip, @neg = codigo_neg FROM #tiendas WHERE id = @i;
        SELECT @t0 = SYSDATETIME(), @estado = NULL, @mensaje = NULL, @leidos = 0;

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

            -- V4: categoría por producto. Sin venta por producto del día lanza error: la tienda queda en
            -- ERROR y no se graba. Si usó la mezcla guardada del día, @mensaje lo dice (queda en la bitácora).
            IF @leidos > 0
                EXEC vta.rvd_CategorizarPorProducto
                    @fecha = @fecha, @tienda = @tienda, @codigo_neg = @neg, @origen = 'kio', @ip = @ip,
                    @guardar = @guardar_mezcla, @resultado = @mensaje OUTPUT;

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
            INSERT INTO #simulacion_tienda (tienda, estado, documentos, segundos, mensaje)
            VALUES (@tienda, @estado, @leidos, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0, @mensaje);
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
        -- 1. Por tienda. SIMULADO con mensaje NULL = categorizada con la venta por producto de esta lectura.
        --    ERROR = con el 03 activo, esa tienda no se grabaría.
        SELECT s.tienda, s.estado, s.documentos, s.segundos, s.mensaje,
               CAST(SUM(x.venta_sin_iva) AS DECIMAL(18, 2)) AS simulado_venta_sin_iva,
               g.guardado_venta_sin_iva, g.guardado_ultimo_bloque
        FROM #simulacion_tienda s
        LEFT JOIN #simulacion x ON x.tienda = s.tienda
        OUTER APPLY (SELECT SUM(v.rvd_venta_sin_iva) AS guardado_venta_sin_iva,
                            MAX(v.rvd_bloque)        AS guardado_ultimo_bloque
                     FROM vta.vw_rvd_resumen_ultimo_bloque v
                     WHERE v.rvd_fecha = @fecha_dia AND v.rvd_codigo_tie = s.tienda) g
        GROUP BY s.tienda, s.estado, s.documentos, s.segundos, s.mensaje,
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

-- ─── 7. Prueba del reparto con datos de ejemplo (solo tablas temporales) ────────────
-- 4 documentos sin categoría (venta, venta con propina, reembolso y uno de 0.01) y una mezcla
-- 54% / 45.7% / 0.3%. Esperado: prueba_reparto = OK. Venta sin IVA: panaderia 56.36, otros 0.37,
-- restaurante 66.613333 (total 123.343333, igual que antes); las 3 ventas y el reembolso quedan en
-- restaurante (la mayor).
DROP TABLE IF EXISTS #documentos, #mezcla_categoria, #prueba_antes;

CREATE TABLE #documentos (
    categoria         VARCHAR(20)    NULL,
    es_reembolso      INT            NOT NULL,
    cuenta_venta      INT            NOT NULL,
    venta_sin_iva     DECIMAL(18, 6) NOT NULL,
    iva               DECIMAL(18, 6) NOT NULL,
    venta_con_iva     DECIMAL(18, 6) NOT NULL,
    propina           DECIMAL(18, 6) NOT NULL,
    reembolso_sin_iva DECIMAL(18, 6) NOT NULL,
    momento           DATETIME       NULL
);
CREATE TABLE #mezcla_categoria (
    categoria          VARCHAR(20)     NOT NULL PRIMARY KEY,
    monto              DECIMAL(18, 4)  NOT NULL,
    monto_sin_catalogo DECIMAL(18, 4)  NOT NULL,
    proporcion         DECIMAL(20, 18) NULL
);

INSERT INTO #documentos (
    categoria, es_reembolso, cuenta_venta, venta_sin_iva, iva, venta_con_iva, propina, reembolso_sin_iva, momento)
VALUES
    (NULL, 0, 1, 100.000000, 12.000000, 112.000000, 0.000000,  0.000000, '2026-12-22T08:00:00'),
    (NULL, 0, 1,  33.333333,  4.000000,  37.333333, 3.333333,  0.000000, '2026-12-22T09:15:00'),
    (NULL, 1, 0, -10.000000, -1.200000, -11.200000, 0.000000, 10.000000, '2026-12-22T10:00:00'),
    (NULL, 0, 1,   0.010000,  0.000000,   0.010000, 0.000000,  0.000000, NULL);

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

SELECT CASE WHEN d.filas = 12
             AND d.sin_categoria = 0
             AND d.ventas = a.ventas AND d.reembolsos = a.reembolsos
             AND d.venta_sin_iva = a.venta_sin_iva AND d.iva = a.iva AND d.venta_con_iva = a.venta_con_iva
             AND d.propina = a.propina AND d.reembolso_sin_iva = a.reembolso_sin_iva
             AND d.pan_venta_sin_iva = 56.36 AND d.otros_venta_sin_iva = 0.37
             AND d.rest_venta_sin_iva = 66.613333
             AND d.rest_ventas = 3 AND d.rest_reembolsos = 1
             AND d.menores_con_mas_de_2_decimales = 0
            THEN 'OK' ELSE 'FALLA' END AS prueba_reparto,
       d.filas, d.sin_categoria, d.venta_sin_iva, a.venta_sin_iva AS venta_sin_iva_antes,
       d.pan_venta_sin_iva, d.otros_venta_sin_iva, d.rest_venta_sin_iva,
       d.rest_ventas, d.rest_reembolsos, d.menores_con_mas_de_2_decimales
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
           SUM(CASE WHEN categoria = 'restaurante' THEN cuenta_venta  ELSE 0 END) AS rest_ventas,
           SUM(CASE WHEN categoria = 'restaurante' THEN es_reembolso  ELSE 0 END) AS rest_reembolsos,
           SUM(CASE WHEN categoria <> 'restaurante'
                     AND (   venta_sin_iva <> ROUND(venta_sin_iva, 2) OR iva <> ROUND(iva, 2)
                          OR venta_con_iva <> ROUND(venta_con_iva, 2) OR propina <> ROUND(propina, 2)
                          OR reembolso_sin_iva <> ROUND(reembolso_sin_iva, 2))
                    THEN 1 ELSE 0 END) AS menores_con_mas_de_2_decimales
    FROM #documentos
) d;

DROP TABLE #documentos, #mezcla_categoria, #prueba_antes;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: todas las columnas en 1 (transaccion_abierta = 1) → COMMIT TRANSACTION;
SELECT
    CASE WHEN OBJECT_ID(N'vta.rvd_CategoriaPorTerminal') IS NULL
          AND NOT EXISTS (SELECT 1 FROM sys.sql_modules WHERE definition LIKE N'%rvd_CategoriaPorTerminal%')
         THEN 1 ELSE 0 END AS sin_categoria_por_caja,
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosGT'))      LIKE N'%vta.rvd_CategorizarPorProducto%'
          AND OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosSV'))      LIKE N'%vta.rvd_CategorizarPorProducto%'
          AND OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_DocumentosGndsale')) LIKE N'%vta.rvd_CategorizarPorProducto%'
         THEN 1 ELSE 0 END AS documentos_sin_categoria,
    CASE WHEN OBJECT_ID(N'vta.rvt_mcp_mezcla_categoria_producto', N'U') IS NOT NULL THEN 1 ELSE 0 END AS tabla_mezcla,
    CASE WHEN OBJECT_ID(N'vta.rvd_RepartirDocumentosPorMezcla', N'P')    IS NOT NULL THEN 1 ELSE 0 END AS sp_reparto,
    CASE WHEN OBJECT_ID(N'vta.rvd_CategorizarPorProducto', N'P')         IS NOT NULL THEN 1 ELSE 0 END AS sp_categoria,
    CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_ImportarVentaRanking')) LIKE N'%vta.rvd_CategorizarPorProducto%'
          AND OBJECT_DEFINITION(OBJECT_ID(N'vta.rvd_ImportarVentaRanking')) LIKE N'%@simular%'
         THEN 1 ELSE 0 END AS importacion_por_producto,
    @@TRANCOUNT AS transaccion_abierta;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0

-- ─── Después del COMMIT ─────────────────────────────────────────────────────────────
-- 1. Simulación (no graba nada): una tienda por país, hoy hasta la hora. Devuelve dos resultados:
--    por tienda (estado, mensaje, total simulado contra el último bloque grabado) y la venta por categoría.
--    El total simulado y el grabado deben ser casi iguales (difieren solo por la venta posterior al bloque).
--    Para el día de ayer completo, agregar @fecha = 'YYYYMMDD'.
-- EXEC vta.rvd_ImportarVentaRanking @tienda_filtro = 134,    @negocio_filtro = 1, @simular = 1;
-- EXEC vta.rvd_ImportarVentaRanking @tienda_filtro = 503163, @negocio_filtro = 2, @simular = 1;
-- EXEC vta.rvd_ImportarVentaRanking @tienda_filtro = 1003,   @negocio_filtro = 3, @simular = 1;
--
-- 2. Seguimiento del job (después de una o dos corridas).
--    a) Tiendas en ERROR o con la mezcla guardada del día (debería salir vacía o casi):
-- SELECT lik_codigo_tie, lik_estado, lik_mensaje, COUNT(*) AS corridas, MAX(lik_ejecucion) AS ultima
-- FROM vta.rvt_lik_log_importacion_kio
-- WHERE lik_fecha_negocio = CAST(GETDATE() AS DATE)
--   AND lik_ejecucion >= DATEADD(HOUR, -2, SYSDATETIME())
--   AND (lik_estado = 'ERROR' OR lik_mensaje LIKE N'Categoría%')
-- GROUP BY lik_codigo_tie, lik_estado, lik_mensaje
-- ORDER BY lik_codigo_tie;
--
--    b) Mezcla del día por tienda y cuánto quedó en Otros por no estar en la tabla de productos:
-- SELECT mcp_codigo_tie, mcp_categoria, CAST(mcp_proporcion * 100 AS DECIMAL(5, 1)) AS pct,
--        mcp_monto, mcp_monto_sin_catalogo, mcp_origen, mcp_actualizado_en
-- FROM vta.rvt_mcp_mezcla_categoria_producto
-- WHERE mcp_fecha = CAST(GETDATE() AS DATE)
-- ORDER BY mcp_codigo_tie, mcp_categoria;
--
--    c) Duración de cada corrida del job (comparar las de antes y después del COMMIT):
-- SELECT lik_ejecucion, COUNT(*) AS tiendas, SUM(lik_segundos) AS segundos_total, MAX(lik_segundos) AS tienda_mas_lenta
-- FROM vta.rvt_lik_log_importacion_kio
-- WHERE lik_ejecucion >= DATEADD(HOUR, -3, SYSDATETIME())
-- GROUP BY lik_ejecucion
-- ORDER BY lik_ejecucion DESC;
