-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN UAT: Azure SQL, base D365Retail_UAT ███   (DEV 04 de 06)
-- SP nuevos de Proyección (smb_net): carga del Excel, listado, edición y borrado
-- ════════════════════════════════════════════════════════════════════════════════════
-- dbo.IFC_Pr_Proy_CargarDistribucion   Vista previa (@Confirmar = 0, no escribe) y carga (@Confirmar = 1).
--                                      MISMA REGLA QUE FLASK, fila por fila y en el orden del archivo:
--                                        1. Si ya existe esa fila (TIPO + tienda + fecha + artículo) con
--                                           ESTATUS 1 (ya en 365)            → sin acción.
--                                        2. Si existe con ESTATUS 0          → actualiza la cantidad de TODAS
--                                           las filas pendientes de esa tienda + fecha + artículo, de
--                                           cualquier TIPO (así lo hace Flask; la vista previa lo informa
--                                           en la columna CambiaOtrosTipos).
--                                        3. Si no existe                     → inserta.
--                                      Diferencias con Flask: todo en UNA transacción (todo o nada), sin SQL
--                                      armado con texto, y la vista previa informa (no bloquea): TIPO nuevo,
--                                      artículo en otro TIPO, producto/tienda sin catálogo.
-- dbo.IFC_Pr_Proy_ListarDistribucion   "Ver carga actual": mismas vistas de Flask (mi intermedia, mi 365, en 365,
--                                      en intermedia, todo), con rango de fechas y LEFT JOIN a los catálogos
--                                      (Flask ocultaba las filas sin producto/tienda en catálogo).
-- dbo.IFC_Pr_Proy_ActualizarCantidad   Edición en línea de la cantidad (solo filas en intermedia), como Flask.
-- dbo.IFC_Pr_Proy_EliminarDistribucion Borrado por filtros (TIPO, tienda, artículos, rango; solo ESTATUS 0),
--                                      como Flask. @Confirmar = 0 solo cuenta (para el diálogo de confirmación).
--
-- Concurrencia: carga, edición y borrado toman el candado de aplicación 'IFC_Proy_Escritura' en modo
-- exclusivo; el envío a 365 (script 05) lo toma compartido. Así una carga no cambia cantidades a mitad
-- de un envío (eso dejaría filas sin marcar como enviadas y se reenviarían).
--
-- Requiere 01 y 03 confirmados. Idempotente (CREATE OR ALTER).
-- Transacción sin COMMIT automático. Azure SQL no permite USE: conectarse a D365Retail_UAT.

SET XACT_ABORT ON;
SET NOCOUNT ON;

IF DB_NAME() NOT LIKE N'D365Retail%'
    THROW 50000, 'Conectarse a la base D365Retail_UAT antes de correr este script.', 1;
IF OBJECT_ID(N'dbo.IFC_Distribuciones_v2', N'U') IS NULL
    THROW 50001, 'Falta dbo.IFC_Distribuciones_v2: correr y confirmar primero el script 01.', 1;

BEGIN TRANSACTION;
GO

-- ════════════════════════════════════════════════════════════════════════════════════
-- Carga del Excel
--   @Filas: JSON con las filas de la hoja DATOS, en el orden del archivo:
--     [{"fila": 2, "codigoTienda": "100", "fecha": "2026-12-12", "codigoArt": "6042",
--       "cantidad": 10, "tipo": "TEMPORADA PANADERIA PT"}, ...]
--   @Confirmar = 0: devuelve 2 resultados (detalle por fila y resumen). No escribe.
--   @Confirmar = 1: si hay filas con error no carga nada (THROW 50102); si no, carga y devuelve el resumen.
-- ════════════════════════════════════════════════════════════════════════════════════
CREATE OR ALTER PROCEDURE dbo.IFC_Pr_Proy_CargarDistribucion
    @Filas     NVARCHAR(MAX),
    @Usuario   NVARCHAR(15),
    @Confirmar BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF ISJSON(@Filas) IS NULL OR ISJSON(@Filas) = 0
        THROW 50100, N'El contenido de la carga no es un JSON válido.', 1;
    IF NULLIF(LTRIM(RTRIM(@Usuario)), N'') IS NULL
        THROW 50101, N'Falta el usuario que realiza la carga.', 1;

    CREATE TABLE #archivo (
        Orden            INT            NOT NULL PRIMARY KEY,   -- posición en el archivo (orden de proceso)
        Fila             INT            NULL,                   -- fila del Excel, para los mensajes
        CodigoTienda     NVARCHAR(400)  COLLATE SQL_Latin1_General_CP1_CI_AS NULL,
        FechaTexto       NVARCHAR(50)   COLLATE SQL_Latin1_General_CP1_CI_AS NULL,
        Fecha            DATE           NULL,
        CodigoArt        NVARCHAR(400)  COLLATE SQL_Latin1_General_CP1_CI_AS NULL,
        CantidadTexto    NVARCHAR(50)   COLLATE SQL_Latin1_General_CP1_CI_AS NULL,
        Cantidad         INT            NULL,
        Tipo             NVARCHAR(400)  COLLATE SQL_Latin1_General_CP1_CI_AS NULL,
        Accion           VARCHAR(30)    NULL,   -- Insertar, Actualizar, SinAccionYaEn365, Error
        Motivo           NVARCHAR(300)  NULL,
        CambiaOtrosTipos NVARCHAR(2000) NULL    -- TIPOS cuya cantidad también cambia (regla de Flask)
    );

    INSERT INTO #archivo (Orden, Fila, CodigoTienda, FechaTexto, CodigoArt, CantidadTexto, Tipo)
    SELECT CAST(j.[key] AS INT) + 1,
           f.fila,
           LTRIM(RTRIM(f.codigoTienda)),
           LTRIM(RTRIM(f.fecha)),
           LTRIM(RTRIM(f.codigoArt)),
           LTRIM(RTRIM(f.cantidad)),
           f.tipo                                   -- el TIPO se guarda tal como viene (igual que Flask)
    FROM OPENJSON(@Filas) j
    CROSS APPLY OPENJSON(j.[value]) WITH (
        fila         INT           '$.fila',
        codigoTienda NVARCHAR(400) '$.codigoTienda',
        fecha        NVARCHAR(50)  '$.fecha',
        codigoArt    NVARCHAR(400) '$.codigoArt',
        cantidad     NVARCHAR(50)  '$.cantidad',
        tipo         NVARCHAR(400) '$.tipo'
    ) f;

    IF NOT EXISTS (SELECT 1 FROM #archivo)
        THROW 50103, N'El archivo no tiene filas para cargar.', 1;

    UPDATE #archivo
    SET Fila     = COALESCE(Fila, Orden),
        Fecha    = TRY_CONVERT(DATE, FechaTexto, 23),
        Cantidad = TRY_CONVERT(INT, CantidadTexto);

    -- Validación de datos (Flask no validaba: una fila mala detenía la carga a medias).
    UPDATE #archivo
    SET Motivo = CASE
            WHEN NULLIF(CodigoTienda, N'') IS NULL           THEN N'Falta CODIGO TIENDA.'
            WHEN LEN(CodigoTienda) > 15                      THEN N'CODIGO TIENDA tiene más de 15 caracteres.'
            WHEN Fecha IS NULL                               THEN N'FECHA inválida.'
            WHEN NULLIF(CodigoArt, N'') IS NULL              THEN N'Falta CODIGO ART.'
            WHEN LEN(CodigoArt) > 10                         THEN N'CODIGO ART tiene más de 10 caracteres.'
            WHEN Cantidad IS NULL                            THEN N'CANTIDAD inválida (debe ser un número entero).'
            WHEN NULLIF(LTRIM(RTRIM(Tipo)), N'') IS NULL     THEN N'Falta TIPO.'
            WHEN LEN(Tipo) > 100                             THEN N'TIPO tiene más de 100 caracteres.'
        END;

    UPDATE #archivo SET Accion = 'Error' WHERE Motivo IS NOT NULL;

    IF @Confirmar = 1 AND EXISTS (SELECT 1 FROM #archivo WHERE Accion = 'Error')
    BEGIN
        DECLARE @MsgErrores NVARCHAR(400) = CONCAT(
            N'El archivo tiene ', (SELECT COUNT(*) FROM #archivo WHERE Accion = 'Error'),
            N' fila(s) con error. No se cargó nada: corrige el archivo y vuelve a cargarlo.');
        THROW 50102, @MsgErrores, 1;
    END;

    -- Copia de trabajo: filas existentes de las mismas tienda + fecha + artículo (cualquier TIPO y ESTATUS).
    CREATE TABLE #trabajo (
        IdTrabajo    INT IDENTITY(1, 1) PRIMARY KEY,
        ID_Linea     INT           NULL,
        Tipo         NVARCHAR(100) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
        Fecha        DATE          NOT NULL,
        CodigoTienda NVARCHAR(15)  COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
        CodigoArt    NVARCHAR(10)  COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
        Cantidad     INT           NULL,
        Estatus      INT           NOT NULL,
        EsNueva      BIT           NOT NULL DEFAULT (0),
        Modificada   BIT           NOT NULL DEFAULT (0)
    );
    CREATE INDEX IX_trabajo ON #trabajo (CodigoTienda, Fecha, CodigoArt, Estatus) INCLUDE (Tipo);

    IF @Confirmar = 1
    BEGIN
        BEGIN TRANSACTION;

        DECLARE @Lock INT;
        EXEC @Lock = sys.sp_getapplock @Resource = N'IFC_Proy_Escritura', @LockMode = 'Exclusive',
                                       @LockOwner = 'Transaction', @LockTimeout = 60000;
        IF @Lock < 0
            THROW 50104, N'Hay otra carga o un envío a 365 en curso. Intenta de nuevo en un momento.', 1;

        -- UPDLOCK + HOLDLOCK: nadie cambia estas filas hasta el COMMIT.
        INSERT INTO #trabajo (ID_Linea, Tipo, Fecha, CodigoTienda, CodigoArt, Cantidad, Estatus)
        SELECT d.ID_Linea, d.TIPO, d.FECHA, d.CODIGO_TIENDA, d.CODIGO_ART, d.CANTIDAD, d.ESTATUS
        FROM dbo.IFC_Distribuciones_v2 d WITH (UPDLOCK, HOLDLOCK)
        WHERE EXISTS (SELECT 1 FROM #archivo a
                      WHERE a.Accion IS NULL
                        AND a.CodigoTienda = d.CODIGO_TIENDA
                        AND a.Fecha        = d.FECHA
                        AND a.CodigoArt    = d.CODIGO_ART);
    END
    ELSE
    BEGIN
        INSERT INTO #trabajo (ID_Linea, Tipo, Fecha, CodigoTienda, CodigoArt, Cantidad, Estatus)
        SELECT d.ID_Linea, d.TIPO, d.FECHA, d.CODIGO_TIENDA, d.CODIGO_ART, d.CANTIDAD, d.ESTATUS
        FROM dbo.IFC_Distribuciones_v2 d
        WHERE EXISTS (SELECT 1 FROM #archivo a
                      WHERE a.Accion IS NULL
                        AND a.CodigoTienda = d.CODIGO_TIENDA
                        AND a.Fecha        = d.FECHA
                        AND a.CodigoArt    = d.CODIGO_ART);
    END;

    -- Proceso fila por fila en el orden del archivo (misma secuencia que Flask).
    DECLARE @Orden INT, @Tienda NVARCHAR(15), @Fecha DATE, @Art NVARCHAR(10), @Cant INT, @Tipo NVARCHAR(100);

    SELECT @Orden = MIN(Orden) FROM #archivo WHERE Accion IS NULL;

    WHILE @Orden IS NOT NULL
    BEGIN
        SELECT @Tienda = CodigoTienda, @Fecha = Fecha, @Art = CodigoArt, @Cant = Cantidad, @Tipo = Tipo
        FROM #archivo WHERE Orden = @Orden;

        IF EXISTS (SELECT 1 FROM #trabajo
                   WHERE Tipo = @Tipo AND CodigoTienda = @Tienda AND Fecha = @Fecha AND CodigoArt = @Art AND Estatus = 1)
        BEGIN
            UPDATE #archivo SET Accion = 'SinAccionYaEn365' WHERE Orden = @Orden;
        END
        ELSE IF EXISTS (SELECT 1 FROM #trabajo
                        WHERE Tipo = @Tipo AND CodigoTienda = @Tienda AND Fecha = @Fecha AND CodigoArt = @Art AND Estatus = 0)
        BEGIN
            UPDATE #archivo
            SET Accion = 'Actualizar',
                CambiaOtrosTipos = (SELECT STRING_AGG(t.Tipo, N' | ')
                                    FROM #trabajo t
                                    WHERE t.CodigoTienda = @Tienda AND t.Fecha = @Fecha AND t.CodigoArt = @Art
                                      AND t.Estatus = 0 AND t.Tipo <> @Tipo)
            WHERE Orden = @Orden;

            -- Regla de Flask: la actualización no filtra por TIPO.
            UPDATE #trabajo
            SET Cantidad = @Cant, Modificada = 1
            WHERE CodigoTienda = @Tienda AND Fecha = @Fecha AND CodigoArt = @Art AND Estatus = 0;
        END
        ELSE
        BEGIN
            INSERT INTO #trabajo (ID_Linea, Tipo, Fecha, CodigoTienda, CodigoArt, Cantidad, Estatus, EsNueva)
            VALUES (NULL, @Tipo, @Fecha, @Tienda, @Art, @Cant, 0, 1);

            UPDATE #archivo SET Accion = 'Insertar' WHERE Orden = @Orden;
        END;

        SELECT @Orden = MIN(Orden) FROM #archivo WHERE Accion IS NULL AND Orden > @Orden;
    END;

    IF @Confirmar = 1
    BEGIN
        UPDATE d
        SET CANTIDAD    = t.Cantidad,
            USR_UPDATE  = @Usuario,
            UPDATE_DATE = GETDATE()
        FROM dbo.IFC_Distribuciones_v2 d
        JOIN #trabajo t ON t.ID_Linea = d.ID_Linea
        WHERE t.EsNueva = 0 AND t.Modificada = 1;

        -- Una fila insertada y luego actualizada por otra fila del mismo archivo queda con datos de
        -- actualización, como en Flask (insert y luego update).
        INSERT INTO dbo.IFC_Distribuciones_v2
            (CODIGO_TIENDA, FECHA, CODIGO_ART, CANTIDAD, TIPO, CREATION_DATE, UPDATE_DATE, USR_CREA, USR_UPDATE, ESTATUS)
        SELECT t.CodigoTienda, t.Fecha, t.CodigoArt, t.Cantidad, t.Tipo, GETDATE(),
               CASE WHEN t.Modificada = 1 THEN GETDATE() END,
               @Usuario,
               CASE WHEN t.Modificada = 1 THEN @Usuario END,
               0
        FROM #trabajo t
        WHERE t.EsNueva = 1;

        COMMIT TRANSACTION;
    END
    ELSE
    BEGIN
        -- Resultado 1 (solo vista previa): detalle por fila con avisos informativos.
        SELECT a.Orden,
               a.Fila,
               a.CodigoTienda,
               st.NombreTienda,
               a.Fecha,
               a.CodigoArt,
               pr.NombreProducto,
               a.Cantidad,
               a.Tipo,
               a.Accion,
               a.Motivo,
               a.CambiaOtrosTipos,
               ot.OtrosTipos,
               CAST(CASE WHEN a.Accion <> 'Error'
                          AND NOT EXISTS (SELECT 1 FROM dbo.IFC_Distribuciones_v2 x WHERE x.TIPO = a.Tipo)
                         THEN 1 ELSE 0 END AS BIT) AS TipoNuevo,
               CAST(CASE WHEN pr.Item  IS NULL AND a.Accion <> 'Error' THEN 0 ELSE 1 END AS BIT) AS ProductoExiste,
               CAST(CASE WHEN st.Store IS NULL AND a.Accion <> 'Error' THEN 0 ELSE 1 END AS BIT) AS TiendaExiste
        FROM #archivo a
        OUTER APPLY (SELECT TOP (1) s.ISSRETSTOREID AS Store, s.[NAME] AS NombreTienda
                     FROM dbo.ISSRetailStores s
                     WHERE s.ISSRETSTOREID COLLATE DATABASE_DEFAULT = a.CodigoTienda COLLATE DATABASE_DEFAULT) st
        OUTER APPLY (SELECT TOP (1) p.ITEMNUMBER AS Item, p.PRODUCTNAME AS NombreProducto
                     FROM dbo.ISSRetailProducts p
                     WHERE p.ITEMNUMBER COLLATE DATABASE_DEFAULT = a.CodigoArt COLLATE DATABASE_DEFAULT) pr
        -- Otros TIPOS donde está el mismo artículo para esa tienda y fecha (posible duplicado al enviar).
        OUTER APPLY (SELECT STRING_AGG(CONCAT(o.Tipo, CASE o.Estatus WHEN 1 THEN N' (ya en 365)' ELSE N' (pendiente)' END), N' | ')
                            AS OtrosTipos
                     FROM (SELECT DISTINCT t.Tipo, t.Estatus
                           FROM #trabajo t
                           WHERE t.CodigoTienda = a.CodigoTienda AND t.Fecha = a.Fecha AND t.CodigoArt = a.CodigoArt
                             AND t.Tipo <> a.Tipo) o) ot
        ORDER BY a.Orden;
    END;

    -- Resultado 2 (o único, al confirmar): resumen con los mismos contadores que mostraba Flask.
    SELECT COUNT(*)                                                       AS TotalFilas,
           SUM(CASE WHEN Accion = 'Insertar'         THEN 1 ELSE 0 END)   AS Insertadas,
           SUM(CASE WHEN Accion = 'Actualizar'       THEN 1 ELSE 0 END)   AS Actualizadas,
           SUM(CASE WHEN Accion = 'SinAccionYaEn365' THEN 1 ELSE 0 END)   AS SinAccion,
           SUM(CASE WHEN Accion = 'Error'            THEN 1 ELSE 0 END)   AS ConError,
           SUM(CASE WHEN CambiaOtrosTipos IS NOT NULL THEN 1 ELSE 0 END)  AS CambianOtrosTipos,
           SUM(CASE WHEN Cantidad = 0 AND Accion <> 'Error' THEN 1 ELSE 0 END) AS ConCantidadCero
    FROM #archivo;
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    PRINT N'ERROR: la transacción se revirtió. No se ejecuta nada más; revisar el mensaje anterior.';
    SET NOEXEC ON;
END;
GO

-- ════════════════════════════════════════════════════════════════════════════════════
-- Listado ("Ver carga actual")
--   @Usuario NULL = todos; si viene, filas creadas o modificadas por ese usuario (como Flask).
--   @Estatus NULL = todos; 0 = en intermedia; 1 = en 365.
--   @FechaFin NULL = sin límite superior (Flask usaba la fecha máxima de la tabla).
-- ════════════════════════════════════════════════════════════════════════════════════
CREATE OR ALTER PROCEDURE dbo.IFC_Pr_Proy_ListarDistribucion
    @FechaInicio DATE,
    @FechaFin    DATE         = NULL,
    @Estatus     INT          = NULL,
    @Usuario     NVARCHAR(15) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF @FechaInicio IS NULL
        THROW 50105, N'Falta la fecha de inicio.', 1;

    SELECT d.ID_Linea        AS IdLinea,
           d.TIPO            AS Tipo,
           d.FECHA           AS Fecha,
           d.CODIGO_TIENDA   AS CodigoTienda,
           st.TiendaD365,
           st.NombreTienda,
           d.CODIGO_ART      AS CodigoArt,
           pr.NombreProducto,
           d.CANTIDAD        AS Cantidad,
           d.ESTATUS         AS Estatus,
           d.CREATION_DATE   AS FechaCreacion,
           d.USR_CREA        AS UsuarioCreacion,
           d.UPDATE_DATE     AS FechaModificacion,
           d.USR_UPDATE      AS UsuarioModificacion
    FROM dbo.IFC_Distribuciones_v2 d
    OUTER APPLY (SELECT TOP (1) s.STORENUMBER AS TiendaD365, s.[NAME] AS NombreTienda
                 FROM dbo.ISSRetailStores s
                 WHERE s.ISSRETSTOREID COLLATE DATABASE_DEFAULT = d.CODIGO_TIENDA COLLATE DATABASE_DEFAULT) st
    OUTER APPLY (SELECT TOP (1) p.PRODUCTNAME AS NombreProducto
                 FROM dbo.ISSRetailProducts p
                 WHERE p.ITEMNUMBER COLLATE DATABASE_DEFAULT = d.CODIGO_ART COLLATE DATABASE_DEFAULT) pr
    WHERE d.FECHA >= @FechaInicio
      AND (@FechaFin IS NULL OR d.FECHA <= @FechaFin)
      AND (@Estatus  IS NULL OR d.ESTATUS = @Estatus)
      AND (@Usuario  IS NULL OR d.USR_CREA = @Usuario OR d.USR_UPDATE = @Usuario)
    ORDER BY d.TIPO, d.FECHA, d.CODIGO_TIENDA, d.CODIGO_ART
    OPTION (RECOMPILE);
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    PRINT N'ERROR: la transacción se revirtió. No se ejecuta nada más; revisar el mensaje anterior.';
    SET NOEXEC ON;
END;
GO

-- ════════════════════════════════════════════════════════════════════════════════════
-- Edición en línea de la cantidad (como /updateQty de Flask: por llave completa y solo ESTATUS 0)
-- ════════════════════════════════════════════════════════════════════════════════════
CREATE OR ALTER PROCEDURE dbo.IFC_Pr_Proy_ActualizarCantidad
    @Tipo         NVARCHAR(100),
    @Fecha        DATE,
    @CodigoTienda NVARCHAR(15),
    @CodigoArt    NVARCHAR(10),
    @Cantidad     INT,
    @Usuario      NVARCHAR(15)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @Cantidad IS NULL OR @Cantidad < 0
        THROW 50110, N'La cantidad debe ser un número entero mayor o igual a 0.', 1;
    IF NULLIF(LTRIM(RTRIM(@Usuario)), N'') IS NULL
        THROW 50101, N'Falta el usuario que realiza el cambio.', 1;

    BEGIN TRANSACTION;

    DECLARE @Lock INT;
    EXEC @Lock = sys.sp_getapplock @Resource = N'IFC_Proy_Escritura', @LockMode = 'Exclusive',
                                   @LockOwner = 'Transaction', @LockTimeout = 60000;
    IF @Lock < 0
        THROW 50104, N'Hay una carga o un envío a 365 en curso. Intenta de nuevo en un momento.', 1;

    UPDATE dbo.IFC_Distribuciones_v2
    SET CANTIDAD    = @Cantidad,
        USR_UPDATE  = @Usuario,
        UPDATE_DATE = GETDATE()
    WHERE TIPO = @Tipo AND FECHA = @Fecha AND CODIGO_TIENDA = @CodigoTienda AND CODIGO_ART = @CodigoArt
      AND ESTATUS = 0;

    IF @@ROWCOUNT = 0
    BEGIN
        IF EXISTS (SELECT 1 FROM dbo.IFC_Distribuciones_v2
                   WHERE TIPO = @Tipo AND FECHA = @Fecha AND CODIGO_TIENDA = @CodigoTienda AND CODIGO_ART = @CodigoArt
                     AND ESTATUS = 1)
            THROW 50111, N'La fila ya fue enviada a 365: no se puede modificar.', 1;
        THROW 50112, N'La fila no existe (puede que la hayan borrado).', 1;
    END;

    COMMIT TRANSACTION;

    SELECT ID_Linea AS IdLinea, CANTIDAD AS Cantidad, UPDATE_DATE AS FechaModificacion, USR_UPDATE AS UsuarioModificacion
    FROM dbo.IFC_Distribuciones_v2
    WHERE TIPO = @Tipo AND FECHA = @Fecha AND CODIGO_TIENDA = @CodigoTienda AND CODIGO_ART = @CodigoArt
      AND ESTATUS = 0;
END;
GO

IF @@TRANCOUNT = 0
BEGIN
    PRINT N'ERROR: la transacción se revirtió. No se ejecuta nada más; revisar el mensaje anterior.';
    SET NOEXEC ON;
END;
GO

-- ════════════════════════════════════════════════════════════════════════════════════
-- Borrado por filtros (como /deleteItemsINT de Flask; solo filas en intermedia)
--   @Tipo / @CodigoTienda NULL = todos. @Articulos: uno o varios códigos separados por coma; NULL = todos.
--   @Confirmar = 0: solo cuenta lo que se borraría. @Confirmar = 1: borra y devuelve lo borrado.
-- ════════════════════════════════════════════════════════════════════════════════════
CREATE OR ALTER PROCEDURE dbo.IFC_Pr_Proy_EliminarDistribucion
    @FechaInicio  DATE,
    @FechaFin     DATE,
    @Tipo         NVARCHAR(100)  = NULL,
    @CodigoTienda NVARCHAR(15)   = NULL,
    @Articulos    NVARCHAR(2000) = NULL,
    @Confirmar    BIT            = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @FechaInicio IS NULL OR @FechaFin IS NULL
        THROW 50120, N'Las fechas de inicio y fin son obligatorias.', 1;
    IF @FechaFin < @FechaInicio
        THROW 50121, N'La fecha fin no puede ser menor que la fecha de inicio.', 1;

    CREATE TABLE #articulos (CodigoArt NVARCHAR(10) COLLATE SQL_Latin1_General_CP1_CI_AS PRIMARY KEY);

    INSERT INTO #articulos (CodigoArt)
    SELECT DISTINCT LTRIM(RTRIM(value))
    FROM STRING_SPLIT(@Articulos, N',')
    WHERE NULLIF(LTRIM(RTRIM(value)), N'') IS NOT NULL
      AND LEN(LTRIM(RTRIM(value))) <= 10;

    DECLARE @FiltrarArticulos BIT = CASE WHEN NULLIF(LTRIM(RTRIM(@Articulos)), N'') IS NULL THEN 0 ELSE 1 END;

    IF @Confirmar = 1
    BEGIN
        BEGIN TRANSACTION;

        DECLARE @Lock INT;
        EXEC @Lock = sys.sp_getapplock @Resource = N'IFC_Proy_Escritura', @LockMode = 'Exclusive',
                                       @LockOwner = 'Transaction', @LockTimeout = 60000;
        IF @Lock < 0
            THROW 50104, N'Hay una carga o un envío a 365 en curso. Intenta de nuevo en un momento.', 1;

        DECLARE @Borradas TABLE (Tipo NVARCHAR(100), CodigoTienda NVARCHAR(15));

        DELETE d
        OUTPUT deleted.TIPO, deleted.CODIGO_TIENDA INTO @Borradas (Tipo, CodigoTienda)
        FROM dbo.IFC_Distribuciones_v2 d
        WHERE d.ESTATUS = 0
          AND d.FECHA BETWEEN @FechaInicio AND @FechaFin
          AND (@Tipo IS NULL OR d.TIPO = @Tipo)
          AND (@CodigoTienda IS NULL OR d.CODIGO_TIENDA = @CodigoTienda)
          AND (@FiltrarArticulos = 0 OR EXISTS (SELECT 1 FROM #articulos a WHERE a.CodigoArt = d.CODIGO_ART));

        COMMIT TRANSACTION;

        SELECT COUNT(*) AS Filas, COUNT(DISTINCT Tipo) AS Tipos, COUNT(DISTINCT CodigoTienda) AS Tiendas
        FROM @Borradas;
    END
    ELSE
    BEGIN
        SELECT COUNT(*) AS Filas, COUNT(DISTINCT d.TIPO) AS Tipos, COUNT(DISTINCT d.CODIGO_TIENDA) AS Tiendas
        FROM dbo.IFC_Distribuciones_v2 d
        WHERE d.ESTATUS = 0
          AND d.FECHA BETWEEN @FechaInicio AND @FechaFin
          AND (@Tipo IS NULL OR d.TIPO = @Tipo)
          AND (@CodigoTienda IS NULL OR d.CODIGO_TIENDA = @CodigoTienda)
          AND (@FiltrarArticulos = 0 OR EXISTS (SELECT 1 FROM #articulos a WHERE a.CodigoArt = d.CODIGO_ART));
    END;
END;
GO

SET NOEXEC OFF;
GO

-- ─── CONTROL ─────────────────────────────────────────────────────────────────────────
-- Esperado: los 4 SP con fecha_modificacion de hoy; transaccion_abierta = 1.
SELECT name AS sp, modify_date AS fecha_modificacion
FROM sys.procedures
WHERE name IN (N'IFC_Pr_Proy_CargarDistribucion', N'IFC_Pr_Proy_ListarDistribucion',
               N'IFC_Pr_Proy_ActualizarCantidad', N'IFC_Pr_Proy_EliminarDistribucion')
ORDER BY name;

SELECT @@TRANCOUNT AS transaccion_abierta;

-- Si salen los 4 SP y la transacción sigue abierta, en ESTA MISMA ventana:
-- COMMIT TRANSACTION;
-- (o ROLLBACK TRANSACTION; si falta alguno o hubo error)
