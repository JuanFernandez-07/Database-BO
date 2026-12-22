-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN UAT: Azure SQL, base D365Retail_UAT ███   (DEV 03 de 06)
-- Tablas nuevas del módulo Proyección (smb_net / smb_react)
-- ════════════════════════════════════════════════════════════════════════════════════
-- dbo.IFC_Proy_Parametro       Parámetros editables sin deploy. Hoy: horario en que NO se permite
--                              enviar a 365 (Flask lo tenía fijo en 08:00–14:00 en el código).
--                              Las horas son de GUATEMALA: smb_net las compara con la hora de negocio,
--                              no con el reloj del servidor (en UAT, Azure SQL corre en UTC).
-- dbo.IFC_Proy_EnvioBitacora   Un registro por cada envío a 365 (TIPO + fecha): quién, cuándo,
--                              resultado real, filas enviadas / no enviadas y mensaje de error.
--                              Es lo que permite mostrar "se hizo / no se hizo" sin adivinar.
--
-- No toca IFC_Distribuciones_v2 ni las tablas de traslados de 365.
-- Idempotente: no recrea tablas existentes ni pisa parámetros ya configurados.
-- Transacción sin COMMIT automático. Azure SQL no permite USE: conectarse a D365Retail_UAT.

SET XACT_ABORT ON;
SET NOCOUNT ON;

IF DB_NAME() NOT LIKE N'D365Retail%'
    THROW 50000, 'Conectarse a la base D365Retail_UAT antes de correr este script.', 1;

BEGIN TRANSACTION;

-- ─── Parámetros ──────────────────────────────────────────────────────────────────────
IF OBJECT_ID(N'dbo.IFC_Proy_Parametro', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.IFC_Proy_Parametro (
        par_clave       NVARCHAR(50)  NOT NULL,
        par_valor       NVARCHAR(200) NOT NULL,
        par_descripcion NVARCHAR(300) NULL,
        par_fecha_mod   DATETIME      NOT NULL CONSTRAINT IFC_Proy_Parametro_DF_fecha_mod DEFAULT (GETDATE()),
        par_usuario_mod NVARCHAR(15)  NULL,
        CONSTRAINT IFC_Proy_Parametro_PK PRIMARY KEY CLUSTERED (par_clave)
    );
    PRINT N'Creada dbo.IFC_Proy_Parametro.';
END;

-- Valores iniciales = comportamiento de Flask. Solo se insertan si no existen (no pisa cambios).
INSERT INTO dbo.IFC_Proy_Parametro (par_clave, par_valor, par_descripcion)
SELECT v.clave, v.valor, v.descripcion
FROM (VALUES
    (N'ENVIO_BLOQUEO_ACTIVO', N'1',     N'1 = no se permite enviar a 365 dentro del horario de bloqueo; 0 = sin restricción.'),
    (N'ENVIO_BLOQUEO_INICIO', N'08:00', N'Hora de Guatemala (HH:mm) desde la que NO se permite enviar a 365.'),
    (N'ENVIO_BLOQUEO_FIN',    N'14:00', N'Hora de Guatemala (HH:mm) hasta la que NO se permite enviar a 365 (inclusive).')
) v (clave, valor, descripcion)
WHERE NOT EXISTS (SELECT 1 FROM dbo.IFC_Proy_Parametro p WHERE p.par_clave = v.clave);

-- ─── Bitácora de envíos a 365 ────────────────────────────────────────────────────────
IF OBJECT_ID(N'dbo.IFC_Proy_EnvioBitacora', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.IFC_Proy_EnvioBitacora (
        ebi_id                INT IDENTITY(1, 1) NOT NULL,
        ebi_tipo              NVARCHAR(100)  NOT NULL,
        ebi_fecha             DATE           NOT NULL,   -- fecha de la distribución (FECHA de la intermedia)
        ebi_usuario           NVARCHAR(15)   NOT NULL,
        ebi_inicio            DATETIME       NOT NULL,
        ebi_fin               DATETIME       NULL,
        ebi_estado            VARCHAR(20)    NOT NULL,   -- EnProceso, Ok, Parcial, SinPendientes, Rechazado, Error
        ebi_filas_pendientes  INT            NULL,       -- filas con ESTATUS 0 y cantidad > 0 al iniciar
        ebi_filas_enviadas    INT            NULL,       -- filas que quedaron con línea en el traslado
        ebi_filas_no_enviadas INT            NULL,       -- filas que el SP no pudo enviar (quedan pendientes)
        ebi_encabezados       INT            NULL,       -- traslados creados en InventTransferOrder
        ebi_lineas            INT            NULL,       -- líneas creadas en InventTransferLine
        ebi_mensaje           NVARCHAR(2000) NULL,
        CONSTRAINT IFC_Proy_EnvioBitacora_PK PRIMARY KEY CLUSTERED (ebi_id),
        CONSTRAINT IFC_Proy_EnvioBitacora_CK_estado
            CHECK (ebi_estado IN ('EnProceso', 'Ok', 'Parcial', 'SinPendientes', 'Rechazado', 'Error'))
    );
    PRINT N'Creada dbo.IFC_Proy_EnvioBitacora.';
END;

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID(N'dbo.IFC_Proy_EnvioBitacora') AND name = N'IFC_Proy_EnvioBitacora_IX_inicio')
    CREATE NONCLUSTERED INDEX IFC_Proy_EnvioBitacora_IX_inicio
        ON dbo.IFC_Proy_EnvioBitacora (ebi_inicio)
        INCLUDE (ebi_tipo, ebi_fecha, ebi_usuario, ebi_estado);

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID(N'dbo.IFC_Proy_EnvioBitacora') AND name = N'IFC_Proy_EnvioBitacora_IX_tipo_fecha')
    CREATE NONCLUSTERED INDEX IFC_Proy_EnvioBitacora_IX_tipo_fecha
        ON dbo.IFC_Proy_EnvioBitacora (ebi_tipo, ebi_fecha);

-- ─── CONTROL ─────────────────────────────────────────────────────────────────────────
-- Esperado: 3 parámetros (ACTIVO = 1, INICIO = 08:00, FIN = 14:00 si es la primera vez);
-- bitácora creada y vacía; transaccion_abierta = 1.
SELECT par_clave, par_valor, par_descripcion FROM dbo.IFC_Proy_Parametro ORDER BY par_clave;

SELECT OBJECT_ID(N'dbo.IFC_Proy_EnvioBitacora', N'U') AS bitacora_object_id,
       (SELECT COUNT(*) FROM dbo.IFC_Proy_EnvioBitacora) AS registros_bitacora;

SELECT @@TRANCOUNT AS transaccion_abierta;

-- Si todo cuadra, en ESTA MISMA ventana:
-- COMMIT TRANSACTION;
-- (o ROLLBACK TRANSACTION;)
