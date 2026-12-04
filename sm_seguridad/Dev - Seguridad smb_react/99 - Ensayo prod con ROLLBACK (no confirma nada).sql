-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ ENSAYO EN PRODUCCIÓN — sm_seguridad — Seguridad smb_react — NO CONFIRMA NADA ███
-- ════════════════════════════════════════════════════════════════════════════════════
-- Archivo de PRUEBA (no es un cambio): se corre en prod ANTES de ejecutar los scripts reales.
-- Generado a partir de la carpeta "Actualizar prod - Seguridad smb_react", con el contenido
-- exacto de sus scripts, en el mismo orden, dentro de UNA sola transacción:
--   Paso 1  01 - Estructura.sql
--   Paso 2  02 - Catalogo.sql
--   Paso 3  03 - Reorganizar menu.sql
--   Paso 4  04 - Modulos Laravel.sql
--   Paso 5  05 - Migracion de roles.sql
--   Paso 6  06 - Permiso Estructura del menu.sql
--   Paso 7  Resumen
-- y al final hace ROLLBACK automático. No queda nada en la base.
--
-- Cada paso revisa que el anterior haya terminado; si alguno falla, los siguientes no hacen nada,
-- la transacción se deshace y POST-ENSAYO indica hasta qué paso llegó.
-- Funciona en VS Code (mssql) y en SSMS, sin modo SQLCMD.
--
-- CÓMO CORRERLO: ventana NUEVA conectada a sm_seguridad de PRODUCCIÓN, horario de poco uso,
-- ejecutar completo y NO cancelarlo a la mitad. Último resultado (POST-ENSAYO):
-- COMPLETO, transacciones_abiertas = 0 y "Deshecho: seg no existe".
-- Si por cualquier motivo se corta:   IF @@TRANCOUNT > 0 ROLLBACK;  SELECT @@TRANCOUNT;
-- ════════════════════════════════════════════════════════════════════════════════════

USE sm_seguridad;
GO

-- ════ PASO 0 — Inicio ════
SET XACT_ABORT ON;
SET NOCOUNT ON;
EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = NULL;

IF @@TRANCOUNT > 0
    THROW 50100, 'Ya hay una transacción abierta en esta ventana. Usar una ventana nueva.', 1;

SELECT 'PRE-ENSAYO' AS momento, @@SERVERNAME AS servidor, DB_NAME() AS base,
       CASE WHEN SCHEMA_ID(N'seg') IS NULL THEN 'No existe (esperado)'
            ELSE 'YA EXISTE en prod: avisar antes de seguir' END AS esquema_seg;

BEGIN TRAN;   -- transacción externa del ensayo: todo lo que sigue se deshace al final

EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 0;
GO
-- ════════════════════════════════════════════════════════════════════════════════════
-- PASO 1 — 01 - Estructura.sql
-- ════════════════════════════════════════════════════════════════════════════════════
SET XACT_ABORT ON;
IF @@TRANCOUNT = 0 OR ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) <> 0
    THROW 50101, 'Ensayo detenido: el paso anterior no terminó (ver POST-ENSAYO).', 1;

SET XACT_ABORT ON;

BEGIN TRAN;

    IF SCHEMA_ID(N'seg') IS NULL
        EXEC (N'CREATE SCHEMA seg AUTHORIZATION dbo');

    -- ─── Navegación ──────────────────────────────────────────────────────────

    IF OBJECT_ID(N'seg.nav_mnu_menu', N'U') IS NULL
        CREATE TABLE seg.nav_mnu_menu (
            mnu_codigo       INT IDENTITY(1,1) NOT NULL,
            mnu_nombre       NVARCHAR(150)     NOT NULL,
            mnu_descripcion  NVARCHAR(300)     NULL,
            mnu_icono        NVARCHAR(100)     NULL,
            mnu_orden        INT               NOT NULL CONSTRAINT DF_nav_mnu_menu_orden      DEFAULT (0),
            mnu_estado       BIT               NOT NULL CONSTRAINT DF_nav_mnu_menu_estado     DEFAULT (1),
            mnu_created_by   VARCHAR(100)      NOT NULL,
            mnu_created_at   DATETIME          NOT NULL CONSTRAINT DF_nav_mnu_menu_created_at DEFAULT (GETDATE()),
            mnu_updated_by   VARCHAR(100)      NOT NULL,
            mnu_updated_at   DATETIME          NOT NULL CONSTRAINT DF_nav_mnu_menu_updated_at DEFAULT (GETDATE()),
            CONSTRAINT PK_nav_mnu_menu        PRIMARY KEY CLUSTERED (mnu_codigo),
            CONSTRAINT UQ_nav_mnu_menu_nombre UNIQUE (mnu_nombre)
        );

    IF OBJECT_ID(N'seg.nav_smn_submenu', N'U') IS NULL
    BEGIN
        CREATE TABLE seg.nav_smn_submenu (
            smn_codigo       INT IDENTITY(1,1) NOT NULL,
            smn_codigo_mnu   INT               NOT NULL,
            smn_nombre       NVARCHAR(150)     NOT NULL,
            smn_descripcion  NVARCHAR(300)     NULL,
            smn_icono        NVARCHAR(100)     NULL,
            smn_orden        INT               NOT NULL CONSTRAINT DF_nav_smn_submenu_orden      DEFAULT (0),
            smn_estado       BIT               NOT NULL CONSTRAINT DF_nav_smn_submenu_estado     DEFAULT (1),
            smn_created_by   VARCHAR(100)      NOT NULL,
            smn_created_at   DATETIME          NOT NULL CONSTRAINT DF_nav_smn_submenu_created_at DEFAULT (GETDATE()),
            smn_updated_by   VARCHAR(100)      NOT NULL,
            smn_updated_at   DATETIME          NOT NULL CONSTRAINT DF_nav_smn_submenu_updated_at DEFAULT (GETDATE()),
            CONSTRAINT PK_nav_smn_submenu             PRIMARY KEY CLUSTERED (smn_codigo),
            CONSTRAINT FK_nav_smn_submenu_menu        FOREIGN KEY (smn_codigo_mnu) REFERENCES seg.nav_mnu_menu (mnu_codigo),
            CONSTRAINT UQ_nav_smn_submenu_menu_nombre UNIQUE (smn_codigo_mnu, smn_nombre),
            -- Destino de la FK compuesta de nav_mod_modulo (módulo y submenú en el mismo menú)
            CONSTRAINT UQ_nav_smn_submenu_codigo_menu UNIQUE (smn_codigo, smn_codigo_mnu)
        );
    END;

    -- ─── Seguridad: permisos (antes que módulos, por las FK) ─────────────────

    IF OBJECT_ID(N'seg.acc_per_permiso', N'U') IS NULL
        CREATE TABLE seg.acc_per_permiso (
            per_codigo       INT IDENTITY(1,1) NOT NULL,
            per_clave        VARCHAR(150)      NOT NULL,   -- plan-hornos.devolucion.cerrar-dia-cocina
            per_nombre       NVARCHAR(150)     NOT NULL,   -- Cerrar día de cocina
            per_descripcion  NVARCHAR(300)     NULL,
            per_grupo        NVARCHAR(100)     NULL,       -- para agrupar en la administración
            per_estado       BIT               NOT NULL CONSTRAINT DF_acc_per_permiso_estado     DEFAULT (1),
            per_created_by   VARCHAR(100)      NOT NULL,
            per_created_at   DATETIME          NOT NULL CONSTRAINT DF_acc_per_permiso_created_at DEFAULT (GETDATE()),
            per_updated_by   VARCHAR(100)      NOT NULL,
            per_updated_at   DATETIME          NOT NULL CONSTRAINT DF_acc_per_permiso_updated_at DEFAULT (GETDATE()),
            CONSTRAINT PK_acc_per_permiso       PRIMARY KEY CLUSTERED (per_codigo),
            CONSTRAINT UQ_acc_per_permiso_clave UNIQUE (per_clave)
        );

    IF OBJECT_ID(N'seg.nav_mod_modulo', N'U') IS NULL
    BEGIN
        CREATE TABLE seg.nav_mod_modulo (
            mod_codigo          INT IDENTITY(1,1) NOT NULL,
            mod_codigo_mnu      INT               NOT NULL,
            mod_codigo_smn      INT               NULL,       -- NULL = directo bajo el menú
            mod_codigo_per_ver  INT               NULL,       -- NULL = agrupador (se ve si algún submódulo se ve)
            mod_nombre          NVARCHAR(150)     NOT NULL,
            mod_descripcion     NVARCHAR(300)     NULL,
            mod_path            NVARCHAR(200)     NULL,
            mod_icono           NVARCHAR(100)     NULL,
            mod_orden           INT               NOT NULL CONSTRAINT DF_nav_mod_modulo_orden      DEFAULT (0),
            mod_estado          BIT               NOT NULL CONSTRAINT DF_nav_mod_modulo_estado     DEFAULT (1),
            mod_created_by      VARCHAR(100)      NOT NULL,
            mod_created_at      DATETIME          NOT NULL CONSTRAINT DF_nav_mod_modulo_created_at DEFAULT (GETDATE()),
            mod_updated_by      VARCHAR(100)      NOT NULL,
            mod_updated_at      DATETIME          NOT NULL CONSTRAINT DF_nav_mod_modulo_updated_at DEFAULT (GETDATE()),
            CONSTRAINT PK_nav_mod_modulo         PRIMARY KEY CLUSTERED (mod_codigo),
            CONSTRAINT FK_nav_mod_modulo_menu    FOREIGN KEY (mod_codigo_mnu) REFERENCES seg.nav_mnu_menu (mnu_codigo),
            -- El submenú debe ser del mismo menú (si mod_codigo_smn es NULL no se evalúa)
            CONSTRAINT FK_nav_mod_modulo_submenu FOREIGN KEY (mod_codigo_smn, mod_codigo_mnu)
                REFERENCES seg.nav_smn_submenu (smn_codigo, smn_codigo_mnu),
            CONSTRAINT FK_nav_mod_modulo_permiso FOREIGN KEY (mod_codigo_per_ver) REFERENCES seg.acc_per_permiso (per_codigo)
        );

        CREATE UNIQUE NONCLUSTERED INDEX UX_nav_mod_modulo_path ON seg.nav_mod_modulo (mod_path) WHERE mod_path IS NOT NULL;
        CREATE NONCLUSTERED INDEX IX_nav_mod_modulo_menu    ON seg.nav_mod_modulo (mod_codigo_mnu, mod_codigo_smn);
        CREATE NONCLUSTERED INDEX IX_nav_mod_modulo_permiso ON seg.nav_mod_modulo (mod_codigo_per_ver);
    END;

    IF OBJECT_ID(N'seg.nav_smo_submodulo', N'U') IS NULL
    BEGIN
        CREATE TABLE seg.nav_smo_submodulo (
            smo_codigo          INT IDENTITY(1,1) NOT NULL,
            smo_codigo_mod      INT               NOT NULL,
            smo_codigo_per_ver  INT               NOT NULL,   -- un submódulo siempre es pantalla
            smo_nombre          NVARCHAR(150)     NOT NULL,
            smo_descripcion     NVARCHAR(300)     NULL,
            smo_path            NVARCHAR(200)     NOT NULL,
            smo_icono           NVARCHAR(100)     NULL,
            smo_orden           INT               NOT NULL CONSTRAINT DF_nav_smo_submodulo_orden      DEFAULT (0),
            smo_estado          BIT               NOT NULL CONSTRAINT DF_nav_smo_submodulo_estado     DEFAULT (1),
            smo_created_by      VARCHAR(100)      NOT NULL,
            smo_created_at      DATETIME          NOT NULL CONSTRAINT DF_nav_smo_submodulo_created_at DEFAULT (GETDATE()),
            smo_updated_by      VARCHAR(100)      NOT NULL,
            smo_updated_at      DATETIME          NOT NULL CONSTRAINT DF_nav_smo_submodulo_updated_at DEFAULT (GETDATE()),
            CONSTRAINT PK_nav_smo_submodulo         PRIMARY KEY CLUSTERED (smo_codigo),
            CONSTRAINT FK_nav_smo_submodulo_modulo  FOREIGN KEY (smo_codigo_mod)     REFERENCES seg.nav_mod_modulo (mod_codigo),
            CONSTRAINT FK_nav_smo_submodulo_permiso FOREIGN KEY (smo_codigo_per_ver) REFERENCES seg.acc_per_permiso (per_codigo),
            CONSTRAINT UQ_nav_smo_submodulo_path    UNIQUE (smo_path)
        );

        CREATE NONCLUSTERED INDEX IX_nav_smo_submodulo_modulo  ON seg.nav_smo_submodulo (smo_codigo_mod);
        CREATE NONCLUSTERED INDEX IX_nav_smo_submodulo_permiso ON seg.nav_smo_submodulo (smo_codigo_per_ver);
    END;

    -- ─── Seguridad: roles y asignaciones ─────────────────────────────────────

    IF OBJECT_ID(N'seg.acc_rol_rol', N'U') IS NULL
        CREATE TABLE seg.acc_rol_rol (
            rol_codigo       INT IDENTITY(1,1) NOT NULL,
            rol_codigo_neg   INT               NOT NULL,   -- negocio del rol (lógica, sin FK): los roles son independientes por negocio
            rol_nombre       NVARCHAR(200)     NOT NULL,
            rol_descripcion  NVARCHAR(300)     NULL,
            rol_estado       BIT               NOT NULL CONSTRAINT DF_acc_rol_rol_estado     DEFAULT (1),
            rol_created_by   VARCHAR(100)      NOT NULL,
            rol_created_at   DATETIME          NOT NULL CONSTRAINT DF_acc_rol_rol_created_at DEFAULT (GETDATE()),
            rol_updated_by   VARCHAR(100)      NOT NULL,
            rol_updated_at   DATETIME          NOT NULL CONSTRAINT DF_acc_rol_rol_updated_at DEFAULT (GETDATE()),
            CONSTRAINT PK_acc_rol_rol                 PRIMARY KEY CLUSTERED (rol_codigo),
            CONSTRAINT UQ_acc_rol_rol_negocio_nombre  UNIQUE (rol_codigo_neg, rol_nombre),
            -- Destino de la FK compuesta de acc_uro_usuario_rol (un rol solo se asigna en su negocio)
            CONSTRAINT UQ_acc_rol_rol_codigo_negocio  UNIQUE (rol_codigo, rol_codigo_neg)
        );

    IF OBJECT_ID(N'seg.acc_rpe_rol_permiso', N'U') IS NULL
    BEGIN
        CREATE TABLE seg.acc_rpe_rol_permiso (
            rpe_codigo_rol   INT          NOT NULL,
            rpe_codigo_per   INT          NOT NULL,
            rpe_created_by   VARCHAR(100) NOT NULL,
            rpe_created_at   DATETIME     NOT NULL CONSTRAINT DF_acc_rpe_rol_permiso_created_at DEFAULT (GETDATE()),
            CONSTRAINT PK_acc_rpe_rol_permiso         PRIMARY KEY CLUSTERED (rpe_codigo_rol, rpe_codigo_per),
            CONSTRAINT FK_acc_rpe_rol_permiso_rol     FOREIGN KEY (rpe_codigo_rol) REFERENCES seg.acc_rol_rol (rol_codigo) ON DELETE CASCADE,
            CONSTRAINT FK_acc_rpe_rol_permiso_permiso FOREIGN KEY (rpe_codigo_per) REFERENCES seg.acc_per_permiso (per_codigo)
        );

        CREATE NONCLUSTERED INDEX IX_acc_rpe_rol_permiso_permiso ON seg.acc_rpe_rol_permiso (rpe_codigo_per);
    END;

    IF OBJECT_ID(N'seg.acc_uro_usuario_rol', N'U') IS NULL
    BEGIN
        CREATE TABLE seg.acc_uro_usuario_rol (
            uro_codigo       INT IDENTITY(1,1) NOT NULL,
            uro_codigo_usu   VARCHAR(100)      NOT NULL,   -- sct.seg_usu_usuario.usu_codigo (lógica, sin FK)
            uro_codigo_rol   INT               NOT NULL,
            uro_codigo_neg   INT               NOT NULL,   -- alcance: negocio (lógica, sin FK)
            uro_estado       BIT               NOT NULL CONSTRAINT DF_acc_uro_usuario_rol_estado     DEFAULT (1),
            uro_created_by   VARCHAR(100)      NOT NULL,
            uro_created_at   DATETIME          NOT NULL CONSTRAINT DF_acc_uro_usuario_rol_created_at DEFAULT (GETDATE()),
            uro_updated_by   VARCHAR(100)      NOT NULL,
            uro_updated_at   DATETIME          NOT NULL CONSTRAINT DF_acc_uro_usuario_rol_updated_at DEFAULT (GETDATE()),
            CONSTRAINT PK_acc_uro_usuario_rol         PRIMARY KEY CLUSTERED (uro_codigo),
            -- El rol debe ser del mismo negocio de la asignación
            CONSTRAINT FK_acc_uro_usuario_rol_rol_negocio FOREIGN KEY (uro_codigo_rol, uro_codigo_neg)
                REFERENCES seg.acc_rol_rol (rol_codigo, rol_codigo_neg),
            CONSTRAINT UQ_acc_uro_usuario_rol_usu_rol_neg UNIQUE (uro_codigo_usu, uro_codigo_rol, uro_codigo_neg)
        );

        -- Consulta principal: permisos de un usuario en un negocio
        CREATE NONCLUSTERED INDEX IX_acc_uro_usuario_rol_usu_neg ON seg.acc_uro_usuario_rol (uro_codigo_usu, uro_codigo_neg)
            INCLUDE (uro_codigo_rol, uro_estado);
        CREATE NONCLUSTERED INDEX IX_acc_uro_usuario_rol_rol ON seg.acc_uro_usuario_rol (uro_codigo_rol);
    END;

    -- ─── Migración ───────────────────────────────────────────────────────────

    IF OBJECT_ID(N'seg.acc_peq_permiso_equivalencia', N'U') IS NULL
        CREATE TABLE seg.acc_peq_permiso_equivalencia (
            peq_codigo               INT IDENTITY(1,1) NOT NULL,
            peq_mod_path             NVARCHAR(200)     NOT NULL,  -- sct.seg_mod_modulo.mod_path
            peq_codigo_pri_anterior  INT               NULL,      -- NULL = acceso a la pantalla (seg_rmo_rol_modulo)
            peq_codigo_per           INT               NOT NULL,
            peq_created_at           DATETIME          NOT NULL CONSTRAINT DF_acc_peq_permiso_equivalencia_created_at DEFAULT (GETDATE()),
            CONSTRAINT PK_acc_peq_permiso_equivalencia         PRIMARY KEY CLUSTERED (peq_codigo),
            CONSTRAINT FK_acc_peq_permiso_equivalencia_permiso FOREIGN KEY (peq_codigo_per) REFERENCES seg.acc_per_permiso (per_codigo),
            CONSTRAINT UQ_acc_peq_permiso_equivalencia_origen  UNIQUE (peq_mod_path, peq_codigo_pri_anterior)
        );

    IF OBJECT_ID(N'seg.acc_rmi_rol_migracion', N'U') IS NULL
        CREATE TABLE seg.acc_rmi_rol_migracion (
            rmi_codigo_neg           INT           NOT NULL,   -- sct.seg_rol.rol_codigo_neg
            rmi_codigo_rol_anterior  VARCHAR(100)  NOT NULL,   -- sct.seg_rol.rol_codigo
            rmi_codigo_rol           INT           NOT NULL,
            rmi_firma                VARCHAR(1000) NOT NULL,   -- permisos del rol anterior en ese negocio
            rmi_created_at           DATETIME      NOT NULL CONSTRAINT DF_acc_rmi_rol_migracion_created_at DEFAULT (GETDATE()),
            CONSTRAINT PK_acc_rmi_rol_migracion     PRIMARY KEY CLUSTERED (rmi_codigo_neg, rmi_codigo_rol_anterior),
            CONSTRAINT FK_acc_rmi_rol_migracion_rol FOREIGN KEY (rmi_codigo_rol) REFERENCES seg.acc_rol_rol (rol_codigo) ON DELETE CASCADE
        );

    -- Verificación
    SELECT 'DESPUES' AS momento, t.name AS tabla,
           (SELECT COUNT(*) FROM sys.foreign_keys fk WHERE fk.parent_object_id = t.object_id) AS fks,
           (SELECT COUNT(*) FROM sys.indexes i WHERE i.object_id = t.object_id AND i.index_id > 0) AS indices
    FROM sys.tables t
    WHERE t.schema_id = SCHEMA_ID(N'seg')
    ORDER BY t.name;

    -- Control: ninguna FK del esquema seg debe apuntar a sct (debe salir vacío)
    SELECT 'DESPUES - debe salir vacío' AS momento, fk.name, OBJECT_SCHEMA_NAME(fk.referenced_object_id) AS esquema_destino
    FROM sys.foreign_keys fk
    WHERE OBJECT_SCHEMA_NAME(fk.parent_object_id) = N'seg'
      AND OBJECT_SCHEMA_NAME(fk.referenced_object_id) <> N'seg';

-- Revisar los resultados y ejecutar UNA de estas dos líneas:
-- COMMIT;
-- ROLLBACK;

EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 1;
GO
-- ════════════════════════════════════════════════════════════════════════════════════
-- PASO 2 — 02 - Catalogo.sql
-- ════════════════════════════════════════════════════════════════════════════════════
SET XACT_ABORT ON;
IF @@TRANCOUNT = 0 OR ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) <> 1
    THROW 50101, 'Ensayo detenido: el paso anterior no terminó (ver POST-ENSAYO).', 1;

SET XACT_ABORT ON;

IF OBJECT_ID(N'seg.acc_peq_permiso_equivalencia', N'U') IS NULL
    THROW 50060, 'No existe la estructura del esquema seg. Correr y confirmar primero 01 - Estructura.', 1;

DECLARE @usuarioScript VARCHAR(100) = 'SCRIPT';

-- ─── Datos ───────────────────────────────────────────────────────────────────

DECLARE @menus TABLE (nombre NVARCHAR(150) PRIMARY KEY, descripcion NVARCHAR(300), orden INT NOT NULL);
INSERT INTO @menus (nombre, descripcion, orden) VALUES
    (N'Operaciones',       N'Operación de tiendas y producción', 1),
    (N'Reportes',          N'Reportes',                          2),
    (N'Gestión de Placas', N'Gestión de placas',                 3),
    (N'Ventas',            N'Ventas',                            4),
    (N'P&L',               N'Presupuesto y resultados',          5),
    (N'Administración',    N'Administración del sistema',        6);

DECLARE @submenus TABLE (menu NVARCHAR(150), nombre NVARCHAR(150), orden INT NOT NULL, PRIMARY KEY (menu, nombre));
INSERT INTO @submenus (menu, nombre, orden) VALUES
    (N'Operaciones', N'Producción', 1);

-- path = sct.seg_mod_modulo.mod_path del modelo anterior; pri_anterior NULL = acceso a la pantalla
DECLARE @permisos TABLE (
    clave        VARCHAR(150)  PRIMARY KEY,
    nombre       NVARCHAR(150) NOT NULL,
    grupo        NVARCHAR(100) NOT NULL,
    path         NVARCHAR(200) NOT NULL,
    pri_anterior INT           NULL
);
INSERT INTO @permisos (clave, nombre, grupo, path, pri_anterior) VALUES
    -- Pantallas
    ('plan-hornos.aph.ver',              N'Ver Plan de Hornos',              N'Plan de Hornos', N'/plan-hornos/aph',              NULL),
    ('plan-hornos.pedido-cocina.ver',    N'Ver Pedido Cocina',               N'Plan de Hornos', N'/plan-hornos/pedido-cocina',    NULL),
    ('plan-hornos.proceso-hornos.ver',   N'Ver Proceso de Hornos',           N'Plan de Hornos', N'/plan-hornos/proceso-hornos',   NULL),
    ('plan-hornos.auxiliar.ver',         N'Ver Recepción de Horneado',       N'Plan de Hornos', N'/plan-hornos/auxiliar',         NULL),
    ('plan-hornos.formato-rotacion.ver', N'Ver Control de Repostería',       N'Plan de Hornos', N'/plan-hornos/formato-rotacion', NULL),
    ('plan-hornos.devolucion.ver',       N'Ver Devolución',                  N'Plan de Hornos', N'/plan-hornos/devolucion',       NULL),
    ('plan-hornos.motor-calculo.ver',    N'Ver Motor de Cálculo',            N'Plan de Hornos', N'/plan-hornos/motor-calculo',    NULL),
    ('plan-hornos.control.ver',          N'Ver Control',                     N'Plan de Hornos', N'/plan-hornos/control',          NULL),
    ('plan-hornos.parametrizacion.ver',  N'Ver Parametrización de Tiendas',  N'Plan de Hornos', N'/plan-hornos/parametrizacion',  NULL),
    ('reportes.ver',                     N'Ver Reportes',                    N'Reportes',       N'/reportes',                     NULL),
    ('gestion-placas.ver',               N'Ver Gestión de Placas',           N'Gestión de Placas', N'/gestion-placas',            NULL),
    ('ventas.resumen.ver',               N'Ver Resumen de Ventas',           N'Ventas',         N'/ventas/resumen',               NULL),
    ('ventas.ranking.ver',               N'Ver Ranking de Ventas',           N'Ventas',         N'/ventas/ranking',               NULL),
    ('presupuesto.gastos.ver',           N'Ver Presupuesto de Gastos',       N'P&L',            N'/presupuesto/gastos',           NULL),
    ('admin.seguridad.ver',              N'Ver Administración de Seguridad', N'Administración', N'/admin/seguridad',              NULL),
    -- Acciones (privilegios numéricos del modelo anterior)
    ('plan-hornos.devolucion.devolucion-cocina',    N'Devolución de cocina',           N'Plan de Hornos', N'/plan-hornos/devolucion',    1),
    ('plan-hornos.devolucion.ver-todas',            N'Ver todas las devoluciones',     N'Plan de Hornos', N'/plan-hornos/devolucion',    2),
    ('plan-hornos.devolucion.cerrar-dia-cocina',    N'Cerrar día de cocina',           N'Plan de Hornos', N'/plan-hornos/devolucion',    3),
    ('plan-hornos.devolucion.cerrar-dia-panaderia', N'Cerrar día de panadería',        N'Plan de Hornos', N'/plan-hornos/devolucion',    4),
    ('plan-hornos.pedido-cocina.recepcion-cocina',  N'Recepción de cocina',            N'Plan de Hornos', N'/plan-hornos/pedido-cocina', 1),
    ('plan-hornos.pedido-cocina.enviar-pedido',     N'Enviar pedido de cocina',        N'Plan de Hornos', N'/plan-hornos/pedido-cocina', 2),
    ('reportes.ver-todas-tiendas',                  N'Ver reportes de todas las tiendas', N'Reportes',    N'/reportes',                  1);

-- submenu NULL = directo bajo el menú; permiso_ver NULL = agrupador
DECLARE @modulos TABLE (
    path        NVARCHAR(200) PRIMARY KEY,
    menu        NVARCHAR(150) NOT NULL,
    submenu     NVARCHAR(150) NULL,
    nombre      NVARCHAR(150) NOT NULL,
    permiso_ver VARCHAR(150)  NULL,
    orden       INT           NOT NULL
);
INSERT INTO @modulos (path, menu, submenu, nombre, permiso_ver, orden) VALUES
    (N'/plan-hornos',        N'Operaciones',       N'Producción', N'Plan de Hornos',        NULL,                     1),
    (N'/reportes',           N'Reportes',          NULL,          N'Reportes',              'reportes.ver',           1),
    (N'/gestion-placas',     N'Gestión de Placas', NULL,          N'Gestión de Placas',     'gestion-placas.ver',     1),
    (N'/ventas/resumen',     N'Ventas',            NULL,          N'Resumen de Ventas',     'ventas.resumen.ver',     1),
    (N'/ventas/ranking',     N'Ventas',            NULL,          N'Ranking de Ventas',     'ventas.ranking.ver',     2),
    (N'/presupuesto/gastos', N'P&L',               NULL,          N'Presupuesto de Gastos', 'presupuesto.gastos.ver', 1),
    (N'/admin/seguridad',    N'Administración',    NULL,          N'Seguridad',             'admin.seguridad.ver',    1);

DECLARE @submodulos TABLE (
    path        NVARCHAR(200) PRIMARY KEY,
    modulo_path NVARCHAR(200) NOT NULL,
    nombre      NVARCHAR(150) NOT NULL,
    permiso_ver VARCHAR(150)  NOT NULL,
    orden       INT           NOT NULL
);
INSERT INTO @submodulos (path, modulo_path, nombre, permiso_ver, orden) VALUES
    (N'/plan-hornos/aph',              N'/plan-hornos', N'Plan de Hornos',             'plan-hornos.aph.ver',              1),
    (N'/plan-hornos/pedido-cocina',    N'/plan-hornos', N'Pedido Cocina',              'plan-hornos.pedido-cocina.ver',    2),
    (N'/plan-hornos/proceso-hornos',   N'/plan-hornos', N'Proceso de Hornos',          'plan-hornos.proceso-hornos.ver',   3),
    (N'/plan-hornos/auxiliar',         N'/plan-hornos', N'Recepción de Horneado',      'plan-hornos.auxiliar.ver',         4),
    (N'/plan-hornos/formato-rotacion', N'/plan-hornos', N'Control de Repostería',      'plan-hornos.formato-rotacion.ver', 5),
    (N'/plan-hornos/devolucion',       N'/plan-hornos', N'Devolución',                 'plan-hornos.devolucion.ver',       6),
    (N'/plan-hornos/motor-calculo',    N'/plan-hornos', N'Motor de Cálculo',           'plan-hornos.motor-calculo.ver',    7),
    (N'/plan-hornos/control',          N'/plan-hornos', N'Control',                    'plan-hornos.control.ver',          8),
    (N'/plan-hornos/parametrizacion',  N'/plan-hornos', N'Parametrización de Tiendas', 'plan-hornos.parametrizacion.ver',  9);

-- Aviso: paths/privilegios del catálogo que no existen en el modelo anterior (no detiene el script)
SELECT 'AVISO - path no existe en sct.seg_mod_modulo' AS aviso, p.path
FROM (SELECT DISTINCT path FROM @permisos) p
WHERE NOT EXISTS (SELECT 1 FROM sct.seg_mod_modulo m WHERE m.mod_path = p.path);

SELECT 'AVISO - privilegio no existe en sct.seg_pri_privilegios' AS aviso, p.path, p.pri_anterior, p.clave
FROM @permisos p
WHERE p.pri_anterior IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM sct.seg_pri_privilegios pri
                  JOIN sct.seg_mod_modulo m ON m.mod_codigo = pri.pri_codigo_mod
                  WHERE m.mod_path = p.path AND pri.pri_codigo = p.pri_anterior);

-- ─── Carga ───────────────────────────────────────────────────────────────────

BEGIN TRAN;

    -- Menús
    INSERT INTO seg.nav_mnu_menu (mnu_nombre, mnu_descripcion, mnu_orden, mnu_estado, mnu_created_by, mnu_updated_by)
    SELECT m.nombre, m.descripcion, m.orden, 1, @usuarioScript, @usuarioScript
    FROM @menus m
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_mnu_menu x WHERE x.mnu_nombre = m.nombre);

    -- Submenús
    INSERT INTO seg.nav_smn_submenu (smn_codigo_mnu, smn_nombre, smn_orden, smn_estado, smn_created_by, smn_updated_by)
    SELECT mn.mnu_codigo, s.nombre, s.orden, 1, @usuarioScript, @usuarioScript
    FROM @submenus s
    JOIN seg.nav_mnu_menu mn ON mn.mnu_nombre = s.menu
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_smn_submenu x WHERE x.smn_codigo_mnu = mn.mnu_codigo AND x.smn_nombre = s.nombre);

    -- Permisos
    INSERT INTO seg.acc_per_permiso (per_clave, per_nombre, per_grupo, per_estado, per_created_by, per_updated_by)
    SELECT p.clave, p.nombre, p.grupo, 1, @usuarioScript, @usuarioScript
    FROM @permisos p
    WHERE NOT EXISTS (SELECT 1 FROM seg.acc_per_permiso x WHERE x.per_clave = p.clave);

    -- Equivalencias con el modelo anterior
    INSERT INTO seg.acc_peq_permiso_equivalencia (peq_mod_path, peq_codigo_pri_anterior, peq_codigo_per)
    SELECT p.path, p.pri_anterior, per.per_codigo
    FROM @permisos p
    JOIN seg.acc_per_permiso per ON per.per_clave = p.clave
    WHERE NOT EXISTS (SELECT 1 FROM seg.acc_peq_permiso_equivalencia x
                      WHERE x.peq_mod_path = p.path
                        AND (x.peq_codigo_pri_anterior = p.pri_anterior
                             OR (x.peq_codigo_pri_anterior IS NULL AND p.pri_anterior IS NULL)));

    -- Módulos
    INSERT INTO seg.nav_mod_modulo
        (mod_codigo_mnu, mod_codigo_smn, mod_codigo_per_ver, mod_nombre, mod_path, mod_orden, mod_estado, mod_created_by, mod_updated_by)
    SELECT mn.mnu_codigo, sm.smn_codigo, per.per_codigo, m.nombre, m.path, m.orden, 1, @usuarioScript, @usuarioScript
    FROM @modulos m
    JOIN seg.nav_mnu_menu mn           ON mn.mnu_nombre = m.menu
    LEFT JOIN seg.nav_smn_submenu sm   ON sm.smn_codigo_mnu = mn.mnu_codigo AND sm.smn_nombre = m.submenu
    LEFT JOIN seg.acc_per_permiso per  ON per.per_clave = m.permiso_ver
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_mod_modulo x WHERE x.mod_path = m.path);

    -- Submódulos
    INSERT INTO seg.nav_smo_submodulo
        (smo_codigo_mod, smo_codigo_per_ver, smo_nombre, smo_path, smo_orden, smo_estado, smo_created_by, smo_updated_by)
    SELECT mo.mod_codigo, per.per_codigo, s.nombre, s.path, s.orden, 1, @usuarioScript, @usuarioScript
    FROM @submodulos s
    JOIN seg.nav_mod_modulo mo   ON mo.mod_path = s.modulo_path
    JOIN seg.acc_per_permiso per ON per.per_clave = s.permiso_ver
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_smo_submodulo x WHERE x.smo_path = s.path);

    -- ─── Verificación ────────────────────────────────────────────────────────

    -- Conteos esperados: 6 menús, 1 submenú, 7 módulos, 9 submódulos, 22 permisos, 22 equivalencias
    SELECT 'DESPUES' AS momento,
           (SELECT COUNT(*) FROM seg.nav_mnu_menu)                 AS menus,
           (SELECT COUNT(*) FROM seg.nav_smn_submenu)              AS submenus,
           (SELECT COUNT(*) FROM seg.nav_mod_modulo)               AS modulos,
           (SELECT COUNT(*) FROM seg.nav_smo_submodulo)            AS submodulos,
           (SELECT COUNT(*) FROM seg.acc_per_permiso)              AS permisos,
           (SELECT COUNT(*) FROM seg.acc_peq_permiso_equivalencia) AS equivalencias;

    -- Árbol de navegación resultante
    SELECT 'DESPUES' AS momento,
           mn.mnu_orden, mn.mnu_nombre AS menu,
           sm.smn_nombre AS submenu,
           mo.mod_nombre AS modulo,
           so.smo_nombre AS submodulo,
           COALESCE(so.smo_path, mo.mod_path) AS path,
           COALESCE(ps.per_clave, pm.per_clave, '(agrupador)') AS permiso_ver
    FROM seg.nav_mod_modulo mo
    JOIN seg.nav_mnu_menu mn          ON mn.mnu_codigo = mo.mod_codigo_mnu
    LEFT JOIN seg.nav_smn_submenu sm  ON sm.smn_codigo = mo.mod_codigo_smn
    LEFT JOIN seg.nav_smo_submodulo so ON so.smo_codigo_mod = mo.mod_codigo
    LEFT JOIN seg.acc_per_permiso pm  ON pm.per_codigo = mo.mod_codigo_per_ver
    LEFT JOIN seg.acc_per_permiso ps  ON ps.per_codigo = so.smo_codigo_per_ver
    ORDER BY mn.mnu_orden, sm.smn_orden, mo.mod_orden, so.smo_orden;

    -- Permisos y su origen en el modelo anterior
    SELECT 'DESPUES' AS momento, per.per_grupo, per.per_clave, per.per_nombre,
           peq.peq_mod_path AS path_anterior, peq.peq_codigo_pri_anterior AS privilegio_anterior
    FROM seg.acc_per_permiso per
    LEFT JOIN seg.acc_peq_permiso_equivalencia peq ON peq.peq_codigo_per = per.per_codigo
    ORDER BY per.per_grupo, per.per_clave;

-- Revisar los resultados y ejecutar UNA de estas dos líneas:
-- COMMIT;
-- ROLLBACK;

EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 2;
GO
-- ════════════════════════════════════════════════════════════════════════════════════
-- PASO 3 — 03 - Reorganizar menu.sql
-- ════════════════════════════════════════════════════════════════════════════════════
SET XACT_ABORT ON;
IF @@TRANCOUNT = 0 OR ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) <> 2
    THROW 50101, 'Ensayo detenido: el paso anterior no terminó (ver POST-ENSAYO).', 1;

SET XACT_ABORT ON;

IF OBJECT_ID(N'seg.nav_mnu_menu', N'U') IS NULL
    THROW 50080, 'No existe la estructura del esquema seg. Correr 01 y 02 primero.', 1;

DECLARE @usuarioScript VARCHAR(100) = 'SCRIPT';

DECLARE @menus TABLE (nombre NVARCHAR(150) PRIMARY KEY, icono NVARCHAR(100) NOT NULL, orden INT NOT NULL);
INSERT INTO @menus (nombre, icono, orden) VALUES
    (N'Operaciones',    N'cog-6-tooth',              1),
    (N'Comercial',      N'briefcase',                2),
    (N'Finanzas',       N'banknotes',                3),
    (N'Capital Humano', N'user-group',               4),
    (N'Auditoría',      N'clipboard-document-check', 5),
    (N'Administración', N'shield-check',             6),
    (N'Reportes',       N'document-chart-bar',       7);

DECLARE @submenus TABLE (menu NVARCHAR(150), nombre NVARCHAR(150), icono NVARCHAR(100) NOT NULL, orden INT NOT NULL, PRIMARY KEY (menu, nombre));
INSERT INTO @submenus (menu, nombre, icono, orden) VALUES
    (N'Operaciones', N'Producción', N'wrench-screwdriver', 1),
    (N'Comercial',   N'Ventas',     N'shopping-cart',      1),
    (N'Finanzas',    N'P&L',        N'calculator',         1);

-- Ubicación final de cada módulo (por path). submenu NULL = directo bajo el menú.
DECLARE @ubicacion TABLE (path NVARCHAR(200) PRIMARY KEY, menu NVARCHAR(150) NOT NULL, submenu NVARCHAR(150) NULL, orden INT NOT NULL);
INSERT INTO @ubicacion (path, menu, submenu, orden) VALUES
    (N'/plan-hornos',        N'Operaciones',    N'Producción', 1),
    (N'/gestion-placas',     N'Operaciones',    NULL,          1),
    (N'/ventas/resumen',     N'Comercial',      N'Ventas',     1),
    (N'/ventas/ranking',     N'Comercial',      N'Ventas',     2),
    (N'/presupuesto/gastos', N'Finanzas',       N'P&L',        1),
    (N'/admin/seguridad',    N'Administración', NULL,          1),
    (N'/reportes',           N'Reportes',       NULL,          1);

-- Ícono de cada pantalla (clave de src/config/iconosNavegacion.ts). Solo se asigna si no tiene uno:
-- lo que ya se haya elegido desde Administración → Seguridad no se sobrescribe.
DECLARE @iconos TABLE (path NVARCHAR(200) PRIMARY KEY, icono NVARCHAR(100) NOT NULL);
INSERT INTO @iconos (path, icono) VALUES
    -- Módulos
    (N'/plan-hornos',                  N'fire'),
    (N'/gestion-placas',               N'truck'),
    (N'/ventas/resumen',               N'banknotes'),
    (N'/ventas/ranking',               N'trophy'),
    (N'/presupuesto/gastos',           N'calculator'),
    (N'/admin/seguridad',              N'lock-closed'),
    (N'/reportes',                     N'document-chart-bar'),
    -- Submódulos de Plan de Hornos
    (N'/plan-hornos/aph',              N'clipboard-document-list'),
    (N'/plan-hornos/pedido-cocina',    N'shopping-cart'),
    (N'/plan-hornos/proceso-hornos',   N'fire'),
    (N'/plan-hornos/auxiliar',         N'archive-box'),
    (N'/plan-hornos/formato-rotacion', N'arrow-path'),
    (N'/plan-hornos/devolucion',       N'arrow-uturn-left'),
    (N'/plan-hornos/motor-calculo',    N'cpu-chip'),
    (N'/plan-hornos/control',          N'chart-bar'),
    (N'/plan-hornos/parametrizacion',  N'cog-6-tooth');

-- Aviso: módulos esperados que no existen (no detiene el script)
SELECT 'AVISO - módulo no encontrado' AS aviso, u.path
FROM @ubicacion u
WHERE NOT EXISTS (SELECT 1 FROM seg.nav_mod_modulo m WHERE m.mod_path = u.path);

BEGIN TRAN;

    -- 1. Menús: crear los que faltan y fijar ícono y orden
    INSERT INTO seg.nav_mnu_menu (mnu_nombre, mnu_icono, mnu_orden, mnu_estado, mnu_created_by, mnu_updated_by)
    SELECT m.nombre, m.icono, m.orden, 1, @usuarioScript, @usuarioScript
    FROM @menus m
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_mnu_menu x WHERE x.mnu_nombre = m.nombre);

    UPDATE x
    SET x.mnu_icono = m.icono, x.mnu_orden = m.orden, x.mnu_updated_by = @usuarioScript, x.mnu_updated_at = GETDATE()
    FROM seg.nav_mnu_menu x
    JOIN @menus m ON m.nombre = x.mnu_nombre
    WHERE ISNULL(x.mnu_icono, N'') <> m.icono OR x.mnu_orden <> m.orden;

    -- 2. Submenús: crear los que faltan y fijar ícono y orden
    INSERT INTO seg.nav_smn_submenu (smn_codigo_mnu, smn_nombre, smn_icono, smn_orden, smn_estado, smn_created_by, smn_updated_by)
    SELECT mn.mnu_codigo, s.nombre, s.icono, s.orden, 1, @usuarioScript, @usuarioScript
    FROM @submenus s
    JOIN seg.nav_mnu_menu mn ON mn.mnu_nombre = s.menu
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_smn_submenu x WHERE x.smn_codigo_mnu = mn.mnu_codigo AND x.smn_nombre = s.nombre);

    UPDATE x
    SET x.smn_icono = s.icono, x.smn_orden = s.orden, x.smn_updated_by = @usuarioScript, x.smn_updated_at = GETDATE()
    FROM seg.nav_smn_submenu x
    JOIN seg.nav_mnu_menu mn ON mn.mnu_codigo = x.smn_codigo_mnu
    JOIN @submenus s         ON s.menu = mn.mnu_nombre AND s.nombre = x.smn_nombre
    WHERE ISNULL(x.smn_icono, N'') <> s.icono OR x.smn_orden <> s.orden;

    -- 3. Módulos a su lugar final (menú y submenú van juntos: FK compuesta)
    UPDATE mo
    SET mo.mod_codigo_mnu = mn.mnu_codigo,
        mo.mod_codigo_smn = sm.smn_codigo,
        mo.mod_orden      = u.orden,
        mo.mod_updated_by = @usuarioScript,
        mo.mod_updated_at = GETDATE()
    FROM seg.nav_mod_modulo mo
    JOIN @ubicacion u              ON u.path = mo.mod_path
    JOIN seg.nav_mnu_menu mn       ON mn.mnu_nombre = u.menu
    LEFT JOIN seg.nav_smn_submenu sm ON sm.smn_codigo_mnu = mn.mnu_codigo AND sm.smn_nombre = u.submenu
    WHERE mo.mod_codigo_mnu <> mn.mnu_codigo
       OR ISNULL(mo.mod_codigo_smn, -1) <> ISNULL(sm.smn_codigo, -1)
       OR mo.mod_orden <> u.orden;

    -- 3b. Íconos de módulos y submódulos que aún no tienen uno
    UPDATE mo
    SET mo.mod_icono = i.icono, mo.mod_updated_by = @usuarioScript, mo.mod_updated_at = GETDATE()
    FROM seg.nav_mod_modulo mo
    JOIN @iconos i ON i.path = mo.mod_path
    WHERE mo.mod_icono IS NULL OR mo.mod_icono = N'';

    UPDATE so
    SET so.smo_icono = i.icono, so.smo_updated_by = @usuarioScript, so.smo_updated_at = GETDATE()
    FROM seg.nav_smo_submodulo so
    JOIN @iconos i ON i.path = so.smo_path
    WHERE so.smo_icono IS NULL OR so.smo_icono = N'';

    -- 4. Menús que ya no están en la estructura final y quedaron vacíos
    DELETE x
    FROM seg.nav_mnu_menu x
    WHERE NOT EXISTS (SELECT 1 FROM @menus m WHERE m.nombre = x.mnu_nombre)
      AND NOT EXISTS (SELECT 1 FROM seg.nav_smn_submenu s WHERE s.smn_codigo_mnu = x.mnu_codigo)
      AND NOT EXISTS (SELECT 1 FROM seg.nav_mod_modulo mo WHERE mo.mod_codigo_mnu = x.mnu_codigo);

    -- ─── Verificación ────────────────────────────────────────────────────────

    -- Menús que no se pudieron borrar porque aún tienen contenido (debe salir vacío)
    SELECT 'DESPUES - debe salir vacío' AS momento, x.mnu_codigo, x.mnu_nombre
    FROM seg.nav_mnu_menu x
    WHERE NOT EXISTS (SELECT 1 FROM @menus m WHERE m.nombre = x.mnu_nombre);

    -- Menús finales
    SELECT 'DESPUES' AS momento, mnu_orden, mnu_nombre, mnu_icono, mnu_estado
    FROM seg.nav_mnu_menu
    ORDER BY mnu_orden;

    -- Árbol final
    SELECT 'DESPUES' AS momento,
           mn.mnu_orden, mn.mnu_nombre AS menu,
           sm.smn_nombre AS submenu,
           mo.mod_nombre AS modulo,
           so.smo_nombre AS submodulo,
           COALESCE(so.smo_path, mo.mod_path) AS path,
           COALESCE(so.smo_icono, mo.mod_icono) AS icono
    FROM seg.nav_mnu_menu mn
    LEFT JOIN seg.nav_mod_modulo mo     ON mo.mod_codigo_mnu = mn.mnu_codigo
    LEFT JOIN seg.nav_smn_submenu sm    ON sm.smn_codigo = mo.mod_codigo_smn
    LEFT JOIN seg.nav_smo_submodulo so  ON so.smo_codigo_mod = mo.mod_codigo
    ORDER BY mn.mnu_orden, sm.smn_orden, mo.mod_orden, so.smo_orden;

-- Revisar los resultados y ejecutar UNA de estas dos líneas:
-- COMMIT;
-- ROLLBACK;

EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 3;
GO
-- ════════════════════════════════════════════════════════════════════════════════════
-- PASO 4 — 04 - Modulos Laravel.sql
-- ════════════════════════════════════════════════════════════════════════════════════
SET XACT_ABORT ON;
IF @@TRANCOUNT = 0 OR ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) <> 3
    THROW 50101, 'Ensayo detenido: el paso anterior no terminó (ver POST-ENSAYO).', 1;

SET XACT_ABORT ON;

IF OBJECT_ID(N'seg.nav_mnu_menu', N'U') IS NULL
    THROW 50090, 'No existe la estructura del esquema seg. Correr 01 a 03 primero.', 1;

DECLARE @usuarioScript VARCHAR(100) = 'SCRIPT';
DECLARE @prefijoReact  NVARCHAR(20) = N'/laravel';   -- igual a PREFIJO_PATH_LARAVEL (smb_react) y PrefijoPathReact (smb_net)

-- ─── 1. Menús completos de Laravel (todas sus pantallas como módulos) ─────────
-- menu_sct = nombre exacto de sct.seg_mnu_menu; path_sct limita a una sola pantalla de ese menú.
-- submenu NULL = directo bajo el menú. Íconos: claves de src/config/iconosNavegacion.ts.
DECLARE @reglas TABLE (
    regla          INT           PRIMARY KEY,
    menu_sct       NVARCHAR(150) NOT NULL,
    path_sct       NVARCHAR(200) NULL,
    menu           NVARCHAR(150) NOT NULL,
    submenu        NVARCHAR(150) NULL,
    icono_submenu  NVARCHAR(100) NULL,
    orden_submenu  INT           NULL,
    icono_modulo   NVARCHAR(100) NOT NULL
);
INSERT INTO @reglas VALUES
    (1, N'NÓMINA',     NULL,                  N'Capital Humano', N'Nómina',     N'identification', 1,    N'clock'),
    (2, N'INVENTARIO', NULL,                  N'Operaciones',    N'Inventario', N'archive-box',    2,    N'cube'),
    (3, N'FINANZAS',   N'/finanzas/proyeccion_ventas', N'Finanzas', NULL,         NULL,              NULL, N'presentation-chart-line');

-- ─── 2. CONTABILIDAD: pantallas puntuales, por nombre, a Comercial › Ventas ───
-- padre NULL = módulo directo en el submenú; padre = nombre del agrupador del que cuelga como submódulo.
DECLARE @menuVentas    NVARCHAR(150) = N'Comercial';
DECLARE @submenuVentas NVARCHAR(150) = N'Ventas';
DECLARE @agrupadores TABLE (nombre NVARCHAR(150) PRIMARY KEY, icono NVARCHAR(100) NOT NULL, orden INT NOT NULL);
INSERT INTO @agrupadores VALUES
    (N'Cierre', N'lock-closed', 4);

DECLARE @contabilidad TABLE (nombre_sct NVARCHAR(150) PRIMARY KEY, padre NVARCHAR(150) NULL, icono NVARCHAR(100) NOT NULL, orden INT NOT NULL);
INSERT INTO @contabilidad VALUES
    (N'Lectura de Cajas',   NULL,      N'computer-desktop', 3),   -- después de Resumen (1) y Ranking (2)
    (N'Cuadre de Delivery', N'Cierre', N'truck',            1),
    (N'Corte de Caja',      N'Cierre', N'banknotes',        2),
    (N'Cierre de Día',      N'Cierre', N'calendar-days',    3),   -- así se llama en dev
    (N'Cierre Día',         N'Cierre', N'calendar-days',    3);   -- así se llama en producción

-- ─── Pantallas de Laravel elegidas (lectura de sct) ─────────────────────────
-- tipo M = módulo con pantalla; S = submódulo de un agrupador
CREATE TABLE #laravel (
    path_sct  NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY,
    nombre    NVARCHAR(150) COLLATE DATABASE_DEFAULT NOT NULL,
    tipo      CHAR(1)       NOT NULL,
    menu      NVARCHAR(150) COLLATE DATABASE_DEFAULT NOT NULL,
    submenu   NVARCHAR(150) COLLATE DATABASE_DEFAULT NULL,
    padre     NVARCHAR(150) COLLATE DATABASE_DEFAULT NULL,
    icono     NVARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
    orden     INT           NOT NULL
);

-- Pantallas activas y visibles de Laravel, con el mismo formato de path que validan smb_net y Laravel
-- (/letras-numeros_y/barras, sin // ni / final)
CREATE TABLE #sct (
    menu_sct   NVARCHAR(150) COLLATE DATABASE_DEFAULT NOT NULL,
    mod_nombre NVARCHAR(150) COLLATE DATABASE_DEFAULT NOT NULL,
    mod_path   NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL,
    mod_orden  INT           NOT NULL,
    path_ok    BIT           NOT NULL
);
INSERT INTO #sct (menu_sct, mod_nombre, mod_path, mod_orden, path_ok)
SELECT mn.mnu_nombre, mo.mod_nombre, mo.mod_path, ISNULL(mo.mod_orden, 0),
       CASE WHEN mo.mod_path LIKE N'/%'
             AND mo.mod_path NOT LIKE N'%[^A-Za-z0-9/_-]%'
             AND mo.mod_path NOT LIKE N'%//%'
             AND mo.mod_path NOT LIKE N'%/' THEN 1 ELSE 0 END
FROM sct.seg_mod_modulo mo
JOIN sct.seg_mnu_menu mn ON mn.mnu_codigo = mo.mod_mnu_codigo
WHERE mo.mod_estado = 1 AND mo.mod_visible = 1 AND mo.mod_path IS NOT NULL
  AND mn.mnu_nombre IN (SELECT menu_sct FROM @reglas UNION SELECT N'CONTABILIDAD');

-- Menús completos
INSERT INTO #laravel (path_sct, nombre, tipo, menu, submenu, padre, icono, orden)
SELECT s.mod_path, MIN(s.mod_nombre), 'M', r.menu, r.submenu, NULL, r.icono_modulo,
       ROW_NUMBER() OVER (PARTITION BY r.regla ORDER BY MIN(s.mod_orden), MIN(s.mod_nombre))
FROM #sct s
JOIN @reglas r ON r.menu_sct = s.menu_sct AND (r.path_sct IS NULL OR r.path_sct = s.mod_path)
WHERE s.path_ok = 1
GROUP BY s.mod_path, r.regla, r.menu, r.submenu, r.icono_modulo;

-- Contabilidad (por nombre); si el mismo path ya entró por otra regla, no se repite
INSERT INTO #laravel (path_sct, nombre, tipo, menu, submenu, padre, icono, orden)
SELECT s.mod_path, c.nombre_sct, CASE WHEN c.padre IS NULL THEN 'M' ELSE 'S' END,
       @menuVentas, @submenuVentas, c.padre, c.icono, c.orden
FROM @contabilidad c
JOIN #sct s ON s.menu_sct = N'CONTABILIDAD' AND s.mod_nombre = c.nombre_sct AND s.path_ok = 1
WHERE NOT EXISTS (SELECT 1 FROM #laravel l WHERE l.path_sct = s.mod_path);

-- Resto de CONTABILIDAD: módulos de Comercial › Ventas después de Cierre (orden 5 en adelante)
INSERT INTO #laravel (path_sct, nombre, tipo, menu, submenu, padre, icono, orden)
SELECT s.mod_path, MIN(s.mod_nombre), 'M', @menuVentas, @submenuVentas, NULL, N'document-text',
       4 + ROW_NUMBER() OVER (ORDER BY MIN(s.mod_orden), MIN(s.mod_nombre))
FROM #sct s
WHERE s.menu_sct = N'CONTABILIDAD' AND s.path_ok = 1
  AND NOT EXISTS (SELECT 1 FROM @contabilidad c WHERE c.nombre_sct = s.mod_nombre)
  AND NOT EXISTS (SELECT 1 FROM #laravel l WHERE l.path_sct = s.mod_path)
GROUP BY s.mod_path;

-- ─── Avisos (no detienen el script) ──────────────────────────────────────────
SELECT 'AVISO - regla sin pantallas en Laravel' AS aviso, r.menu_sct, r.path_sct
FROM @reglas r
WHERE NOT EXISTS (SELECT 1 FROM #laravel l WHERE l.menu = r.menu AND ISNULL(l.submenu, N'') = ISNULL(r.submenu, N'') AND l.padre IS NULL AND l.icono = r.icono_modulo);

-- (una pantalla con dos nombres posibles, misma posición, solo avisa si no existe ninguno)
SELECT 'AVISO - pantalla de CONTABILIDAD esperada que no existe en esta base' AS aviso, c.nombre_sct
FROM @contabilidad c
WHERE NOT EXISTS (SELECT 1 FROM #sct s WHERE s.menu_sct = N'CONTABILIDAD' AND s.mod_nombre = c.nombre_sct)
  AND NOT EXISTS (SELECT 1 FROM @contabilidad c2
                  JOIN #sct s2 ON s2.menu_sct = N'CONTABILIDAD' AND s2.mod_nombre = c2.nombre_sct
                  WHERE ISNULL(c2.padre, N'') = ISNULL(c.padre, N'') AND c2.orden = c.orden);

SELECT 'AVISO - pantalla de CONTABILIDAD fuera de la estructura (se agrega como módulo de Ventas)' AS aviso, s.mod_nombre, s.mod_path
FROM #sct s
WHERE s.menu_sct = N'CONTABILIDAD'
  AND NOT EXISTS (SELECT 1 FROM @contabilidad c WHERE c.nombre_sct = s.mod_nombre);

SELECT 'AVISO - path con formato no soportado (no se agrega)' AS aviso, s.menu_sct, s.mod_nombre, s.mod_path
FROM #sct s
WHERE s.path_ok = 0
  AND (EXISTS (SELECT 1 FROM @reglas r WHERE r.menu_sct = s.menu_sct AND (r.path_sct IS NULL OR r.path_sct = s.mod_path))
       OR EXISTS (SELECT 1 FROM @contabilidad c WHERE s.menu_sct = N'CONTABILIDAD' AND c.nombre_sct = s.mod_nombre));

-- Lo que se va a agregar
SELECT 'ANTES - pantallas de Laravel a agregar' AS momento, l.menu, l.submenu, l.padre AS agrupador,
       l.nombre, l.tipo, l.path_sct, @prefijoReact + l.path_sct AS path_react,
       'laravel' + REPLACE(l.path_sct, N'/', N'.') + '.ver' AS permiso
FROM #laravel l
ORDER BY l.menu, l.submenu, l.padre, l.orden;

BEGIN TRAN;

    -- 1. Menús (ya existen desde 03; se crean solo si faltan)
    INSERT INTO seg.nav_mnu_menu (mnu_nombre, mnu_orden, mnu_estado, mnu_created_by, mnu_updated_by)
    SELECT DISTINCT l.menu, 99, 1, @usuarioScript, @usuarioScript
    FROM #laravel l
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_mnu_menu x WHERE x.mnu_nombre = l.menu);

    -- 2. Submenús (Nómina, Inventario; Ventas ya existe desde 03)
    INSERT INTO seg.nav_smn_submenu (smn_codigo_mnu, smn_nombre, smn_icono, smn_orden, smn_estado, smn_created_by, smn_updated_by)
    SELECT mn.mnu_codigo, d.submenu, d.icono, d.orden, 1, @usuarioScript, @usuarioScript
    FROM (SELECT DISTINCT l.menu, l.submenu,
                 COALESCE(r.icono_submenu, N'shopping-cart') AS icono, COALESCE(r.orden_submenu, 1) AS orden
          FROM #laravel l
          LEFT JOIN @reglas r ON r.menu = l.menu AND r.submenu = l.submenu
          WHERE l.submenu IS NOT NULL) d
    JOIN seg.nav_mnu_menu mn ON mn.mnu_nombre = d.menu
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_smn_submenu x WHERE x.smn_codigo_mnu = mn.mnu_codigo AND x.smn_nombre = d.submenu);

    -- 3. Permiso "ver" de cada pantalla
    INSERT INTO seg.acc_per_permiso (per_clave, per_nombre, per_grupo, per_estado, per_created_by, per_updated_by)
    SELECT 'laravel' + REPLACE(l.path_sct, N'/', N'.') + '.ver',
           N'Ver ' + l.nombre,
           COALESCE(l.padre, l.submenu, l.menu),
           1, @usuarioScript, @usuarioScript
    FROM #laravel l
    WHERE NOT EXISTS (SELECT 1 FROM seg.acc_per_permiso x
                      WHERE x.per_clave = 'laravel' + REPLACE(l.path_sct, N'/', N'.') + '.ver');

    -- 4. Módulos con pantalla (solo los que aún no existen: lo editado desde Administración no se pisa)
    INSERT INTO seg.nav_mod_modulo (mod_codigo_mnu, mod_codigo_smn, mod_codigo_per_ver, mod_nombre, mod_path,
                                    mod_icono, mod_orden, mod_estado, mod_created_by, mod_updated_by)
    SELECT mn.mnu_codigo, sm.smn_codigo, per.per_codigo, l.nombre, @prefijoReact + l.path_sct,
           l.icono, l.orden, 1, @usuarioScript, @usuarioScript
    FROM #laravel l
    JOIN seg.nav_mnu_menu mn         ON mn.mnu_nombre = l.menu
    LEFT JOIN seg.nav_smn_submenu sm ON sm.smn_codigo_mnu = mn.mnu_codigo AND sm.smn_nombre = l.submenu
    JOIN seg.acc_per_permiso per     ON per.per_clave = 'laravel' + REPLACE(l.path_sct, N'/', N'.') + '.ver'
    WHERE l.tipo = 'M'
      AND NOT EXISTS (SELECT 1 FROM seg.nav_mod_modulo x WHERE x.mod_path = @prefijoReact + l.path_sct);

    -- 5. Agrupadores (sin pantalla ni permiso propio: se ven si algún submódulo se ve)
    INSERT INTO seg.nav_mod_modulo (mod_codigo_mnu, mod_codigo_smn, mod_codigo_per_ver, mod_nombre, mod_path,
                                    mod_icono, mod_orden, mod_estado, mod_created_by, mod_updated_by)
    SELECT mn.mnu_codigo, sm.smn_codigo, NULL, a.nombre, NULL, a.icono, a.orden, 1, @usuarioScript, @usuarioScript
    FROM @agrupadores a
    JOIN seg.nav_mnu_menu mn    ON mn.mnu_nombre = @menuVentas
    JOIN seg.nav_smn_submenu sm ON sm.smn_codigo_mnu = mn.mnu_codigo AND sm.smn_nombre = @submenuVentas
    WHERE EXISTS (SELECT 1 FROM #laravel l WHERE l.padre = a.nombre)
      AND NOT EXISTS (SELECT 1 FROM seg.nav_mod_modulo x
                      WHERE x.mod_codigo_smn = sm.smn_codigo AND x.mod_nombre = a.nombre AND x.mod_path IS NULL);

    -- 6. Submódulos dentro de su agrupador
    INSERT INTO seg.nav_smo_submodulo (smo_codigo_mod, smo_codigo_per_ver, smo_nombre, smo_path,
                                       smo_icono, smo_orden, smo_estado, smo_created_by, smo_updated_by)
    SELECT ag.mod_codigo, per.per_codigo, l.nombre, @prefijoReact + l.path_sct,
           l.icono, l.orden, 1, @usuarioScript, @usuarioScript
    FROM #laravel l
    JOIN seg.nav_mnu_menu mn     ON mn.mnu_nombre = l.menu
    JOIN seg.nav_smn_submenu sm  ON sm.smn_codigo_mnu = mn.mnu_codigo AND sm.smn_nombre = l.submenu
    JOIN seg.nav_mod_modulo ag   ON ag.mod_codigo_smn = sm.smn_codigo AND ag.mod_nombre = l.padre AND ag.mod_path IS NULL
    JOIN seg.acc_per_permiso per ON per.per_clave = 'laravel' + REPLACE(l.path_sct, N'/', N'.') + '.ver'
    WHERE l.tipo = 'S'
      AND NOT EXISTS (SELECT 1 FROM seg.nav_smo_submodulo x WHERE x.smo_path = @prefijoReact + l.path_sct);

    -- 7. Equivalencia sct → seg (la usa 05 - Migracion de roles para pasar el acceso de cada rol)
    INSERT INTO seg.acc_peq_permiso_equivalencia (peq_mod_path, peq_codigo_pri_anterior, peq_codigo_per)
    SELECT l.path_sct, NULL, per.per_codigo
    FROM #laravel l
    JOIN seg.acc_per_permiso per ON per.per_clave = 'laravel' + REPLACE(l.path_sct, N'/', N'.') + '.ver'
    WHERE NOT EXISTS (SELECT 1 FROM seg.acc_peq_permiso_equivalencia x
                      WHERE x.peq_mod_path = l.path_sct AND x.peq_codigo_pri_anterior IS NULL);

    -- ─── Verificación ────────────────────────────────────────────────────────

    -- Pantallas elegidas que no quedaron en el menú (debe salir vacío)
    SELECT 'DESPUES - debe salir vacío' AS momento, l.nombre, l.path_sct
    FROM #laravel l
    WHERE NOT EXISTS (SELECT 1 FROM seg.nav_mod_modulo mo WHERE mo.mod_path = @prefijoReact + l.path_sct)
      AND NOT EXISTS (SELECT 1 FROM seg.nav_smo_submodulo so WHERE so.smo_path = @prefijoReact + l.path_sct);

    -- Árbol de las pantallas de Laravel y cuántos roles de sct tienen hoy cada una
    SELECT 'DESPUES' AS momento, mn.mnu_nombre AS menu, sm.smn_nombre AS submenu,
           mo.mod_nombre AS modulo, so.smo_nombre AS submodulo,
           COALESCE(so.smo_path, mo.mod_path) AS path, per.per_clave,
           (SELECT COUNT(DISTINCT CONCAT(rmo.rmo_codigo_neg, '-', rmo.rmo_codigo_rol))
            FROM sct.seg_rmo_rol_modulo rmo
            JOIN sct.seg_mod_modulo smo ON smo.mod_codigo = rmo.rmo_codigo_mod AND smo.mod_mnu_codigo = rmo.rmo_codigo_mnu
            WHERE smo.mod_path = peq.peq_mod_path AND rmo.rmo_estado = 1) AS roles_sct_con_acceso
    FROM seg.nav_mod_modulo mo
    JOIN seg.nav_mnu_menu mn                       ON mn.mnu_codigo = mo.mod_codigo_mnu
    LEFT JOIN seg.nav_smn_submenu sm               ON sm.smn_codigo = mo.mod_codigo_smn
    LEFT JOIN seg.nav_smo_submodulo so             ON so.smo_codigo_mod = mo.mod_codigo
    JOIN seg.acc_per_permiso per                   ON per.per_codigo = COALESCE(so.smo_codigo_per_ver, mo.mod_codigo_per_ver)
    LEFT JOIN seg.acc_peq_permiso_equivalencia peq ON peq.peq_codigo_per = per.per_codigo AND peq.peq_codigo_pri_anterior IS NULL
    WHERE COALESCE(so.smo_path, mo.mod_path) LIKE @prefijoReact + N'/%'
    ORDER BY mn.mnu_orden, sm.smn_orden, mo.mod_orden, so.smo_orden;

-- Revisar los resultados y ejecutar UNA de estas dos líneas.
-- Luego correr 05 - Migracion de roles y 06 - Permiso Estructura del menu.
-- COMMIT;
-- ROLLBACK;

DROP TABLE IF EXISTS #laravel;
DROP TABLE IF EXISTS #sct;
EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 4;
GO
-- ════════════════════════════════════════════════════════════════════════════════════
-- PASO 5 — 05 - Migracion de roles.sql
-- ════════════════════════════════════════════════════════════════════════════════════
SET XACT_ABORT ON;
IF @@TRANCOUNT = 0 OR ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) <> 4
    THROW 50101, 'Ensayo detenido: el paso anterior no terminó (ver POST-ENSAYO).', 1;

SET XACT_ABORT ON;

DECLARE @usuarioScript VARCHAR(100) = 'MIGRACION';

IF NOT EXISTS (SELECT 1 FROM seg.acc_peq_permiso_equivalencia)
    THROW 50070, 'No hay catálogo de permisos. Correr y confirmar primero 02 - Catalogo.', 1;

IF EXISTS (SELECT 1 FROM seg.acc_rol_rol         WHERE rol_created_by <> @usuarioScript)
   OR EXISTS (SELECT 1 FROM seg.acc_uro_usuario_rol WHERE uro_created_by <> @usuarioScript)
    THROW 50071, 'El modelo nuevo ya tiene roles o asignaciones creados fuera de la migración. No se reconstruye para no perder esos cambios.', 1;

DROP TABLE IF EXISTS #otorgado;
DROP TABLE IF EXISTS #rolNeg;
DROP TABLE IF EXISTS #rolNuevo;

BEGIN TRAN;

    -- ─── 0. Reconstrucción: quitar lo migrado anteriormente ─────────────────
    DELETE FROM seg.acc_uro_usuario_rol;      -- todo es de MIGRACION (validado arriba)
    DELETE FROM seg.acc_rol_rol;              -- cascada: acc_rpe_rol_permiso y acc_rmi_rol_migracion

    -- ─── 1. Permisos de cada rol anterior en cada negocio ───────────────────
    -- COLLATE DATABASE_DEFAULT: tempdb puede tener otra collation que sm_seguridad
    CREATE TABLE #otorgado (
        neg INT          NOT NULL,
        rol VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
        per INT          NOT NULL,
        PRIMARY KEY (neg, rol, per)
    );

    INSERT INTO #otorgado (neg, rol, per)
    SELECT rmo.rmo_codigo_neg, rmo.rmo_codigo_rol, peq.peq_codigo_per
    FROM sct.seg_rmo_rol_modulo rmo
    JOIN sct.seg_mod_modulo m                    ON m.mod_codigo = rmo.rmo_codigo_mod
    JOIN seg.acc_peq_permiso_equivalencia peq    ON peq.peq_mod_path = m.mod_path
                                                AND peq.peq_codigo_pri_anterior IS NULL
    WHERE rmo.rmo_estado = 1
    UNION
    SELECT rpr.rpr_codigo_neg, rpr.rpr_codigo_rol, peq.peq_codigo_per
    FROM sct.SEG_RPR_ROL_PRIVILEGIO rpr
    JOIN sct.seg_mod_modulo m                    ON m.mod_codigo = rpr.rpr_codigo_mod
    JOIN seg.acc_peq_permiso_equivalencia peq    ON peq.peq_mod_path = m.mod_path
                                                AND peq.peq_codigo_pri_anterior = rpr.rpr_codigo_pri
    WHERE rpr.rpr_estado IS NULL OR rpr.rpr_estado = 1;

    -- ─── 2. Firma de permisos por rol anterior activo y negocio ─────────────
    CREATE TABLE #rolNeg (
        neg    INT           NOT NULL,
        rol    VARCHAR(100)  COLLATE DATABASE_DEFAULT NOT NULL,
        nombre NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL,
        firma  VARCHAR(1000) COLLATE DATABASE_DEFAULT NOT NULL,
        PRIMARY KEY (neg, rol)
    );

    INSERT INTO #rolNeg (neg, rol, nombre, firma)
    SELECT o.neg, o.rol, LTRIM(RTRIM(r.rol_nombre)),
           STRING_AGG(CAST(o.per AS VARCHAR(10)), ',') WITHIN GROUP (ORDER BY o.per)
    FROM #otorgado o
    JOIN sct.seg_rol r ON r.rol_codigo_neg = o.neg AND r.rol_codigo = o.rol
    WHERE r.rol_estado = 1
    GROUP BY o.neg, o.rol, LTRIM(RTRIM(r.rol_nombre));

    -- ─── 3. Un rol nuevo por cada rol anterior y negocio (mismo nombre) ─────
    CREATE TABLE #rolNuevo (
        neg              INT           NOT NULL,
        rol              VARCHAR(100)  COLLATE DATABASE_DEFAULT NOT NULL,
        nombre           NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL,
        nombre_anterior  NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL,
        PRIMARY KEY (neg, rol),
        UNIQUE (neg, nombre)
    );

    INSERT INTO #rolNuevo (neg, rol, nombre, nombre_anterior)
    SELECT x.neg, x.rol,
           CASE WHEN x.orden = 1 THEN x.nombre ELSE CONCAT(x.nombre, N' (', x.rol, N')') END,
           x.nombre
    FROM (SELECT neg, rol, nombre,
                 ROW_NUMBER() OVER (PARTITION BY neg, nombre ORDER BY TRY_CAST(rol AS INT), rol) AS orden
          FROM #rolNeg) x;

    -- ─── 4. Roles nuevos ────────────────────────────────────────────────────
    INSERT INTO seg.acc_rol_rol (rol_codigo_neg, rol_nombre, rol_descripcion, rol_estado, rol_created_by, rol_updated_by)
    -- La descripción queda vacía: el origen de cada rol queda en seg.acc_rmi_rol_migracion.
    SELECT v.neg, v.nombre, NULL, 1, @usuarioScript, @usuarioScript
    FROM #rolNuevo v;

    -- ─── 5. Trazabilidad rol anterior (negocio, código) → rol nuevo ─────────
    INSERT INTO seg.acc_rmi_rol_migracion (rmi_codigo_neg, rmi_codigo_rol_anterior, rmi_codigo_rol, rmi_firma)
    SELECT rn.neg, rn.rol, nr.rol_codigo, rn.firma
    FROM #rolNeg rn
    JOIN #rolNuevo v        ON v.neg = rn.neg AND v.rol = rn.rol
    JOIN seg.acc_rol_rol nr ON nr.rol_codigo_neg = v.neg AND nr.rol_nombre = v.nombre;

    -- ─── 6. Permisos de cada rol nuevo ──────────────────────────────────────
    INSERT INTO seg.acc_rpe_rol_permiso (rpe_codigo_rol, rpe_codigo_per, rpe_created_by)
    SELECT DISTINCT rmi.rmi_codigo_rol, o.per, @usuarioScript
    FROM seg.acc_rmi_rol_migracion rmi
    JOIN #otorgado o ON o.neg = rmi.rmi_codigo_neg AND o.rol = rmi.rmi_codigo_rol_anterior;

    -- ─── 7. Asignaciones usuario + rol + negocio ────────────────────────────
    INSERT INTO seg.acc_uro_usuario_rol (uro_codigo_usu, uro_codigo_rol, uro_codigo_neg, uro_estado, uro_created_by, uro_updated_by)
    SELECT DISTINCT uro.uro_codigo_usu, rmi.rmi_codigo_rol, uro.uro_codigo_neg, 1, @usuarioScript, @usuarioScript
    FROM sct.seg_uro_usuario_rol uro
    JOIN seg.acc_rmi_rol_migracion rmi ON rmi.rmi_codigo_neg = uro.uro_codigo_neg
                                      AND rmi.rmi_codigo_rol_anterior = uro.uro_codigo_rol
    WHERE uro.uro_estado = 1
      AND EXISTS (SELECT 1 FROM sct.seg_usu_usuario u WHERE u.usu_codigo = uro.uro_codigo_usu);

    -- ════════════════════════════════════════════════════════════════════════
    -- REPORTES
    -- ════════════════════════════════════════════════════════════════════════

    -- Resumen
    SELECT 'DESPUES' AS momento,
           (SELECT COUNT(*) FROM seg.acc_rol_rol)                          AS roles_nuevos,
           (SELECT COUNT(*) FROM seg.acc_rpe_rol_permiso)                  AS rol_permisos,
           (SELECT COUNT(*) FROM seg.acc_uro_usuario_rol)                  AS asignaciones,
           (SELECT COUNT(DISTINCT uro_codigo_usu) FROM seg.acc_uro_usuario_rol) AS usuarios;

    -- Roles nuevos: negocio, origen, permisos y usuarios
    SELECT 'DESPUES' AS momento, r.rol_codigo, r.rol_codigo_neg AS negocio, r.rol_nombre,
           v.rol AS rol_anterior,
           CASE WHEN v.nombre <> v.nombre_anterior
                THEN 'Renombrado: en este negocio hay otro rol con el mismo nombre' ELSE '' END AS observacion,
           (SELECT STRING_AGG(p.per_clave, ', ') WITHIN GROUP (ORDER BY p.per_clave)
            FROM seg.acc_rpe_rol_permiso rpe JOIN seg.acc_per_permiso p ON p.per_codigo = rpe.rpe_codigo_per
            WHERE rpe.rpe_codigo_rol = r.rol_codigo) AS permisos,
           (SELECT COUNT(DISTINCT u.uro_codigo_usu) FROM seg.acc_uro_usuario_rol u
            WHERE u.uro_codigo_rol = r.rol_codigo) AS usuarios
    FROM seg.acc_rol_rol r
    JOIN #rolNuevo v ON v.neg = r.rol_codigo_neg AND v.nombre = r.rol_nombre
    ORDER BY v.nombre_anterior, r.rol_codigo_neg, r.rol_nombre;

    -- ─── A / A2. Permisos por usuario y negocio, antes vs después ───────────
    WITH antes AS (
        SELECT DISTINCT uro.uro_codigo_usu AS usu, uro.uro_codigo_neg AS neg, o.per
        FROM sct.seg_uro_usuario_rol uro
        JOIN #rolNeg rn   ON rn.neg = uro.uro_codigo_neg AND rn.rol = uro.uro_codigo_rol
        JOIN #otorgado o  ON o.neg = rn.neg AND o.rol = rn.rol
        WHERE uro.uro_estado = 1
          AND EXISTS (SELECT 1 FROM sct.seg_usu_usuario u WHERE u.usu_codigo = uro.uro_codigo_usu)
    ),
    despues AS (
        SELECT DISTINCT u.uro_codigo_usu AS usu, u.uro_codigo_neg AS neg, rpe.rpe_codigo_per AS per
        FROM seg.acc_uro_usuario_rol u
        JOIN seg.acc_rpe_rol_permiso rpe ON rpe.rpe_codigo_rol = u.uro_codigo_rol
        WHERE u.uro_estado = 1
    ),
    diferencias AS (
        SELECT 'A. PIERDE - debe salir vacío' AS validacion, usu, neg, per
        FROM (SELECT usu, neg, per FROM antes EXCEPT SELECT usu, neg, per FROM despues) a
        UNION ALL
        SELECT 'A2. GANA - debe salir vacío' AS validacion, usu, neg, per
        FROM (SELECT usu, neg, per FROM despues EXCEPT SELECT usu, neg, per FROM antes) d
    )
    SELECT d.validacion, d.usu, d.neg, p.per_clave
    FROM diferencias d
    JOIN seg.acc_per_permiso p ON p.per_codigo = d.per
    ORDER BY d.validacion, d.usu, d.neg, p.per_clave;

    -- ─── B. Privilegios que hoy llegan desde otro negocio (informativo) ─────
    WITH privilegios_hoy AS (   -- lógica actual de smb_net: privilegios del usuario en cualquier negocio
        SELECT DISTINCT uro.uro_codigo_usu AS usu, o.per
        FROM sct.seg_uro_usuario_rol uro
        JOIN #otorgado o ON o.neg = uro.uro_codigo_neg AND o.rol = uro.uro_codigo_rol
        JOIN seg.acc_peq_permiso_equivalencia peq ON peq.peq_codigo_per = o.per AND peq.peq_codigo_pri_anterior IS NOT NULL
        WHERE uro.uro_estado = 1
    ),
    negocios_usuario AS (
        SELECT DISTINCT uro_codigo_usu AS usu, uro_codigo_neg AS neg FROM seg.acc_uro_usuario_rol
    ),
    despues AS (
        SELECT DISTINCT u.uro_codigo_usu AS usu, u.uro_codigo_neg AS neg, rpe.rpe_codigo_per AS per
        FROM seg.acc_uro_usuario_rol u
        JOIN seg.acc_rpe_rol_permiso rpe ON rpe.rpe_codigo_rol = u.uro_codigo_rol
    ),
    perdidos AS (
        SELECT n.usu, n.neg, h.per FROM negocios_usuario n JOIN privilegios_hoy h ON h.usu = n.usu
        EXCEPT
        SELECT usu, neg, per FROM despues
    )
    SELECT 'B. INFORMATIVO - hoy lo tiene por el defecto de negocio; en el modelo nuevo no' AS validacion,
           x.usu, x.neg, p.per_clave
    FROM perdidos x
    JOIN seg.acc_per_permiso p ON p.per_codigo = x.per
    ORDER BY x.usu, x.neg, p.per_clave;

    -- ─── C. Roles inactivos que hoy dan acceso en smb_react (informativo) ───
    SELECT 'C. INFORMATIVO - rol inactivo, no se migra' AS validacion,
           r.rol_codigo_neg, r.rol_codigo, r.rol_nombre,
           (SELECT COUNT(*) FROM sct.seg_uro_usuario_rol u
            WHERE u.uro_codigo_neg = r.rol_codigo_neg AND u.uro_codigo_rol = r.rol_codigo AND u.uro_estado = 1) AS usuarios_activos
    FROM sct.seg_rol r
    WHERE ISNULL(r.rol_estado, 0) <> 1
      AND EXISTS (SELECT 1 FROM #otorgado o WHERE o.neg = r.rol_codigo_neg AND o.rol = r.rol_codigo)
    ORDER BY r.rol_nombre, r.rol_codigo_neg;

-- Revisar los resultados y ejecutar UNA de estas dos líneas:
-- COMMIT;
-- ROLLBACK;


-- ─── Después de COMMIT/ROLLBACK: confirmar que no quedó ninguna transacción abierta ───
SELECT s.session_id, s.login_name, s.host_name, s.program_name,
       t.transaction_begin_time, DB_NAME(dt.database_id) AS base,
       r.blocking_session_id
FROM sys.dm_tran_session_transactions st
JOIN sys.dm_tran_active_transactions t    ON t.transaction_id = st.transaction_id
JOIN sys.dm_tran_database_transactions dt ON dt.transaction_id = st.transaction_id
JOIN sys.dm_exec_sessions s               ON s.session_id = st.session_id
LEFT JOIN sys.dm_exec_requests r          ON r.session_id = st.session_id
WHERE DB_NAME(dt.database_id) = 'sm_seguridad'
ORDER BY t.transaction_begin_time;

EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 5;
GO
-- ════════════════════════════════════════════════════════════════════════════════════
-- PASO 6 — 06 - Permiso Estructura del menu.sql
-- ════════════════════════════════════════════════════════════════════════════════════
SET XACT_ABORT ON;
IF @@TRANCOUNT = 0 OR ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) <> 5
    THROW 50101, 'Ensayo detenido: el paso anterior no terminó (ver POST-ENSAYO).', 1;

SET XACT_ABORT ON;

IF OBJECT_ID(N'seg.acc_per_permiso', N'U') IS NULL
    THROW 50090, 'No existe la estructura del esquema seg. Correr 01 a 05 primero.', 1;

DECLARE @usuarioScript VARCHAR(100) = 'SCRIPT';
DECLARE @clave         VARCHAR(150) = 'admin.seguridad.estructura';

DECLARE @roles TABLE (nombre NVARCHAR(200) PRIMARY KEY);
INSERT INTO @roles (nombre) VALUES
    (N'Sistemas');   -- nombre del rol de Sistemas en PRODUCCIÓN

-- Roles que recibirán el permiso (el rol con ese nombre en cada negocio)
DECLARE @destino TABLE (rol_codigo INT PRIMARY KEY, rol_nombre NVARCHAR(200));
INSERT INTO @destino (rol_codigo, rol_nombre)
SELECT r.rol_codigo, r.rol_nombre
FROM seg.acc_rol_rol r
JOIN @roles x ON r.rol_nombre = x.nombre;

IF NOT EXISTS (SELECT 1 FROM @destino)
    THROW 50091, 'No se encontró ningún rol con los nombres de @roles. Revisar el nombre del rol de Sistemas.', 1;

BEGIN TRAN;

    -- 1. Permiso (mismo grupo que el resto de Administración)
    IF NOT EXISTS (SELECT 1 FROM seg.acc_per_permiso WHERE per_clave = @clave)
        INSERT INTO seg.acc_per_permiso (per_clave, per_nombre, per_descripcion, per_grupo, per_estado, per_created_by, per_updated_by)
        VALUES (@clave, N'Administrar estructura del menú',
                N'Crear, editar, ordenar y eliminar menús, submenús, módulos, submódulos y sus acciones.',
                N'Administración', 1, @usuarioScript, @usuarioScript);

    DECLARE @permiso INT = (SELECT per_codigo FROM seg.acc_per_permiso WHERE per_clave = @clave);

    -- 2. Asignarlo a los roles de Sistemas
    INSERT INTO seg.acc_rpe_rol_permiso (rpe_codigo_rol, rpe_codigo_per, rpe_created_by)
    SELECT d.rol_codigo, @permiso, @usuarioScript
    FROM @destino d
    WHERE NOT EXISTS (SELECT 1 FROM seg.acc_rpe_rol_permiso x WHERE x.rpe_codigo_rol = d.rol_codigo AND x.rpe_codigo_per = @permiso);

    -- ─── Verificación ────────────────────────────────────────────────────────

    -- Roles con el permiso
    SELECT 'DESPUES' AS momento, r.rol_codigo, r.rol_nombre
    FROM seg.acc_rpe_rol_permiso rpe
    JOIN seg.acc_rol_rol r ON r.rol_codigo = rpe.rpe_codigo_rol
    WHERE rpe.rpe_codigo_per = @permiso
    ORDER BY r.rol_nombre;

    -- Usuarios que verán la pestaña "Estructura del menú" (y en qué negocios).
    -- Para verla también necesitan admin.seguridad.ver (acceso a la pantalla Seguridad).
    SELECT 'DESPUES' AS momento, uro.uro_codigo_usu AS usuario, uro.uro_codigo_neg AS negocio, r.rol_nombre,
           CASE WHEN EXISTS (
                    SELECT 1 FROM seg.acc_uro_usuario_rol u2
                    JOIN seg.acc_rpe_rol_permiso p2 ON p2.rpe_codigo_rol = u2.uro_codigo_rol
                    JOIN seg.acc_per_permiso pv     ON pv.per_codigo = p2.rpe_codigo_per AND pv.per_clave = 'admin.seguridad.ver'
                    WHERE u2.uro_codigo_usu = uro.uro_codigo_usu AND u2.uro_codigo_neg = uro.uro_codigo_neg AND u2.uro_estado = 1)
                THEN 'Sí' ELSE 'NO - le falta admin.seguridad.ver' END AS entra_a_seguridad
    FROM seg.acc_uro_usuario_rol uro
    JOIN @destino d        ON d.rol_codigo = uro.uro_codigo_rol
    JOIN seg.acc_rol_rol r ON r.rol_codigo = uro.uro_codigo_rol
    WHERE uro.uro_estado = 1
    ORDER BY uro.uro_codigo_usu, uro.uro_codigo_neg;

-- Revisar los resultados y ejecutar UNA de estas dos líneas:
-- COMMIT;
-- ROLLBACK;


-- ─── Después de COMMIT/ROLLBACK: confirmar que no quedó ninguna transacción abierta ───
SELECT s.session_id, s.login_name, s.host_name, s.program_name,
       t.transaction_begin_time, DB_NAME(dt.database_id) AS base,
       r.blocking_session_id
FROM sys.dm_tran_session_transactions st
JOIN sys.dm_tran_active_transactions t    ON t.transaction_id = st.transaction_id
JOIN sys.dm_tran_database_transactions dt ON dt.transaction_id = st.transaction_id
JOIN sys.dm_exec_sessions s               ON s.session_id = st.session_id
LEFT JOIN sys.dm_exec_requests r          ON r.session_id = st.session_id
WHERE DB_NAME(dt.database_id) = 'sm_seguridad'
ORDER BY t.transaction_begin_time;

EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 6;
GO
-- ════════════════════════════════════════════════════════════════════════════════════
-- PASO 7 — Resumen (usa las tablas temporales que dejó la migración)
-- ════════════════════════════════════════════════════════════════════════════════════
SET XACT_ABORT ON;
IF @@TRANCOUNT = 0 OR ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) <> 6
    THROW 50101, 'Ensayo detenido: el paso anterior no terminó (ver POST-ENSAYO).', 1;

WITH antes AS (
    SELECT DISTINCT uro.uro_codigo_usu AS usu, uro.uro_codigo_neg AS neg, o.per
    FROM sct.seg_uro_usuario_rol uro
    JOIN #rolNeg rn  ON rn.neg = uro.uro_codigo_neg AND rn.rol = uro.uro_codigo_rol
    JOIN #otorgado o ON o.neg = rn.neg AND o.rol = rn.rol
    WHERE uro.uro_estado = 1
      AND EXISTS (SELECT 1 FROM sct.seg_usu_usuario u WHERE u.usu_codigo = uro.uro_codigo_usu)
),
despues AS (
    SELECT DISTINCT u.uro_codigo_usu AS usu, u.uro_codigo_neg AS neg, rpe.rpe_codigo_per AS per
    FROM seg.acc_uro_usuario_rol u
    JOIN seg.acc_rpe_rol_permiso rpe ON rpe.rpe_codigo_rol = u.uro_codigo_rol
    WHERE u.uro_estado = 1
),
usuarios_con_permiso AS (
    SELECT DISTINCT u.uro_codigo_usu AS usu, p.per_clave
    FROM seg.acc_uro_usuario_rol u
    JOIN seg.acc_rpe_rol_permiso rpe ON rpe.rpe_codigo_rol = u.uro_codigo_rol
    JOIN seg.acc_per_permiso p       ON p.per_codigo = rpe.rpe_codigo_per
    WHERE u.uro_estado = 1
)
SELECT 'PASO 7 - RESUMEN DEL ENSAYO' AS momento,
       (SELECT COUNT(*) FROM (SELECT usu, neg, per FROM antes   EXCEPT SELECT usu, neg, per FROM despues) x) AS permisos_perdidos_DEBE_SER_0,
       (SELECT COUNT(*) FROM (SELECT usu, neg, per FROM despues EXCEPT SELECT usu, neg, per FROM antes) x
        WHERE x.per <> (SELECT per_codigo FROM seg.acc_per_permiso WHERE per_clave = 'admin.seguridad.estructura')) AS permisos_ganados_DEBE_SER_0,
       (SELECT COUNT(DISTINCT usu) FROM antes)                                    AS usuarios_con_acceso_hoy,
       (SELECT COUNT(DISTINCT uro_codigo_usu) FROM seg.acc_uro_usuario_rol)       AS usuarios_migrados,
       (SELECT COUNT(*) FROM seg.acc_rol_rol)                                     AS roles_nuevos,
       (SELECT COUNT(*) FROM seg.acc_rol_rol r
        WHERE EXISTS (SELECT 1 FROM seg.acc_uro_usuario_rol u
                      WHERE u.uro_codigo_rol = r.rol_codigo AND u.uro_codigo_neg <> r.rol_codigo_neg)) AS roles_asignados_en_otro_negocio_DEBE_SER_0,
       (SELECT COUNT(*) FROM usuarios_con_permiso WHERE per_clave = 'admin.seguridad.ver')        AS usuarios_admin_seguridad_DEBE_SER_MAYOR_0,
       (SELECT COUNT(*) FROM usuarios_con_permiso WHERE per_clave = 'admin.seguridad.estructura') AS usuarios_estructura_menu,
       (SELECT COUNT(*) FROM seg.nav_mod_modulo    WHERE mod_path LIKE N'/laravel/%')
     + (SELECT COUNT(*) FROM seg.nav_smo_submodulo WHERE smo_path LIKE N'/laravel/%')            AS pantallas_laravel_en_menu;

-- Roles por nombre: en cuántos negocios existe cada uno
SELECT 'PASO 7 - Roles por nombre' AS momento, r.rol_nombre,
       COUNT(*) AS negocios,
       STRING_AGG(CAST(r.rol_codigo_neg AS VARCHAR(10)), ', ') WITHIN GROUP (ORDER BY r.rol_codigo_neg) AS lista_negocios
FROM seg.acc_rol_rol r
GROUP BY r.rol_nombre
ORDER BY r.rol_nombre;

-- Árbol final del menú
SELECT 'PASO 7 - Árbol final' AS momento,
       mn.mnu_orden, mn.mnu_nombre AS menu,
       sm.smn_nombre AS submenu,
       mo.mod_nombre AS modulo,
       so.smo_nombre AS submodulo,
       COALESCE(so.smo_path, mo.mod_path) AS path,
       COALESCE(so.smo_icono, mo.mod_icono) AS icono
FROM seg.nav_mnu_menu mn
LEFT JOIN seg.nav_mod_modulo mo     ON mo.mod_codigo_mnu = mn.mnu_codigo
LEFT JOIN seg.nav_smn_submenu sm    ON sm.smn_codigo = mo.mod_codigo_smn
LEFT JOIN seg.nav_smo_submodulo so  ON so.smo_codigo_mod = mo.mod_codigo
ORDER BY mn.mnu_orden, sm.smn_orden, mo.mod_orden, so.smo_orden;

EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = 7;
GO

-- ════════════════════════════════════════════════════════════════════════════════════
-- ROLLBACK AUTOMÁTICO (corre siempre, aunque algún paso haya fallado)
-- ════════════════════════════════════════════════════════════════════════════════════
IF @@TRANCOUNT > 0 ROLLBACK;

SELECT 'POST-ENSAYO' AS momento,
       CASE WHEN ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) = 7
            THEN 'COMPLETO: los 6 scripts corrieron'
            ELSE CONCAT('INCOMPLETO: falló el paso ', ISNULL(CAST(SESSION_CONTEXT(N'ensayo_paso') AS INT), -1) + 1,
                        ' (ver el error en Mensajes)') END AS resultado,
       @@TRANCOUNT AS transacciones_abiertas_DEBE_SER_0,
       CASE WHEN SCHEMA_ID(N'seg') IS NULL THEN 'Deshecho: seg no existe'
            ELSE 'seg existe: revisar si ya existía antes del ensayo' END AS esquema_seg;

DROP TABLE IF EXISTS #otorgado;
DROP TABLE IF EXISTS #rolNeg;
DROP TABLE IF EXISTS #rolNuevo;
DROP TABLE IF EXISTS #laravel;
DROP TABLE IF EXISTS #sct;
EXEC sys.sp_set_session_context @key = N'ensayo_paso', @value = NULL;
GO