-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN UAT: Azure SQL, base D365Retail_UAT ███   (DEV 01 de 02)
-- Tabla intermedia de Proyección (Flask import): misma estructura que producción
-- ════════════════════════════════════════════════════════════════════════════════════
-- Copia de dbo.IFC_Distribuciones_v2 de prod (columnas, PK e índices tal como están en D365Retail).
-- Es la tabla donde se guarda lo cargado desde el Excel ANTES de enviarlo a 365.
--   ESTATUS 0 = en intermedia (pendiente de enviar)   ESTATUS 1 = ya enviado a 365
--
-- La PK (TIPO, FECHA, CODIGO_TIENDA, CODIGO_ART, ESTATUS) ya impide duplicados exactos:
-- no se agrega ningún índice único adicional.
--
-- Idempotente: si la tabla o algún índice ya existe, no lo vuelve a crear.
-- Transacción sin COMMIT automático: revisar el control del final y confirmar a mano.
--
-- Azure SQL no permite USE: abrir la ventana conectada directamente a D365Retail_UAT.

SET XACT_ABORT ON;
SET NOCOUNT ON;

IF DB_NAME() NOT LIKE N'D365Retail%'
    THROW 50000, 'Conectarse a la base D365Retail_UAT antes de correr este script.', 1;

BEGIN TRANSACTION;

IF OBJECT_ID(N'dbo.IFC_Distribuciones_v2', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.IFC_Distribuciones_v2 (
        ID_Linea      INT IDENTITY(1, 1) NOT NULL,
        CODIGO_TIENDA NVARCHAR(15)  COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
        FECHA         DATE          NOT NULL,
        CODIGO_ART    NVARCHAR(10)  COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
        CANTIDAD      INT           NULL,
        TIPO          NVARCHAR(100) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
        CREATION_DATE DATETIME      NULL,
        UPDATE_DATE   DATETIME      NULL,
        USR_CREA      NVARCHAR(15)  COLLATE SQL_Latin1_General_CP1_CI_AS NULL,
        USR_UPDATE    NVARCHAR(15)  COLLATE SQL_Latin1_General_CP1_CI_AS NULL,
        ESTATUS       INT           NOT NULL,
        CONSTRAINT IFC_Distribuciones_v2_PK
            PRIMARY KEY CLUSTERED (TIPO, FECHA, CODIGO_TIENDA, CODIGO_ART, ESTATUS)
    );
    PRINT N'Creada dbo.IFC_Distribuciones_v2.';
END
ELSE
    PRINT N'dbo.IFC_Distribuciones_v2 ya existía: no se modificó.';

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID(N'dbo.IFC_Distribuciones_v2')
                 AND name = N'IFC_Dist_v2EstatusFecha20240805')
    CREATE NONCLUSTERED INDEX IFC_Dist_v2EstatusFecha20240805
        ON dbo.IFC_Distribuciones_v2 (ESTATUS, FECHA)
        INCLUDE (ID_Linea, CANTIDAD, CREATION_DATE, UPDATE_DATE, USR_CREA, USR_UPDATE);

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID(N'dbo.IFC_Distribuciones_v2')
                 AND name = N'IX_update')
    CREATE NONCLUSTERED INDEX IX_update
        ON dbo.IFC_Distribuciones_v2 (CODIGO_TIENDA, FECHA, CODIGO_ART, ESTATUS);

-- ─── CONTROL ─────────────────────────────────────────────────────────────────────────
-- Esperado: 11 columnas; índices IFC_Distribuciones_v2_PK (5 columnas), IFC_Dist_v2EstatusFecha20240805
-- (2 llaves + 6 incluidas) e IX_update (4 columnas); transaccion_abierta = 1.
SELECT COUNT(*) AS columnas
FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.IFC_Distribuciones_v2');

SELECT i.name AS indice, i.type_desc, i.is_primary_key,
       SUM(CASE WHEN ic.is_included_column = 0 THEN 1 ELSE 0 END) AS columnas_llave,
       SUM(CASE WHEN ic.is_included_column = 1 THEN 1 ELSE 0 END) AS columnas_incluidas
FROM sys.indexes i
JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
WHERE i.object_id = OBJECT_ID(N'dbo.IFC_Distribuciones_v2')
GROUP BY i.name, i.type_desc, i.is_primary_key;

SELECT @@TRANCOUNT AS transaccion_abierta;

-- Si todo cuadra, en ESTA MISMA ventana:
 COMMIT TRANSACTION;
-- (o ROLLBACK TRANSACTION; si algo no cuadra)
