-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE, base sm_seguridad ███
-- Seguridad smb_react — ROLES POR NEGOCIO (para bases donde seg YA existe, ej. dev)
-- ════════════════════════════════════════════════════════════════════════════════════
-- Los roles pasan a ser independientes por negocio aunque se llamen igual:
--   - seg.acc_rol_rol.rol_codigo_neg   negocio del rol (nueva columna)
--   - UQ (rol_codigo_neg, rol_nombre)  el nombre es único dentro de cada negocio (antes, en todo el sistema)
--   - FK (uro_codigo_rol, uro_codigo_neg) → acc_rol_rol (rol_codigo, rol_codigo_neg)
--                                       un rol solo se puede asignar en su propio negocio
--
-- Los roles actuales son globales (sin negocio) y no se pueden convertir uno a uno, así que este
-- script BORRA los roles y asignaciones de seg (todos deben venir de la migración) para que
-- 03_seg_Migracion.sql los reconstruya por negocio. No toca sct (Laravel no se entera).
-- Se niega a correr si hay roles o asignaciones creados desde la administración de smb_react.
--
-- ORDEN (cada uno con su COMMIT manual):
--   1. Este script (07)
--   2. 03_seg_Migracion.sql            reconstruye roles y asignaciones por negocio
--   3. 05_seg_PermisoEstructuraMenu.sql  vuelve a dar "Estructura del menú" a Sistemas
-- Entre el COMMIT de este script y el de 03, los usuarios de smb_react en esta base no tienen roles.
--
-- Idempotente: si la columna ya existe, no borra nada y solo completa las restricciones que falten.
-- Transacción sin COMMIT automático.

USE sm_seguridad;
GO
SET XACT_ABORT ON;

IF OBJECT_ID(N'seg.acc_rol_rol', N'U') IS NULL
    THROW 50110, 'No existe seg.acc_rol_rol. Correr primero 01_seg_Estructura.sql.', 1;

DECLARE @usuarioMigracion VARCHAR(100) = 'MIGRACION';
DECLARE @faltaColumna BIT = CASE WHEN COL_LENGTH(N'seg.acc_rol_rol', N'rol_codigo_neg') IS NULL THEN 1 ELSE 0 END;

-- Roles o asignaciones creados a mano (se perderían): mostrar y detener
IF @faltaColumna = 1
   AND (EXISTS (SELECT 1 FROM seg.acc_rol_rol         WHERE rol_created_by <> @usuarioMigracion)
        OR EXISTS (SELECT 1 FROM seg.acc_uro_usuario_rol WHERE uro_created_by <> @usuarioMigracion))
BEGIN
    SELECT 'ROL CREADO A MANO' AS tipo, CAST(rol_codigo AS VARCHAR(20)) AS codigo, rol_nombre AS detalle, rol_created_by AS creado_por
    FROM seg.acc_rol_rol WHERE rol_created_by <> @usuarioMigracion
    UNION ALL
    SELECT 'ASIGNACIÓN CREADA A MANO', CAST(uro_codigo AS VARCHAR(20)),
           CONCAT(uro_codigo_usu, ' / rol ', uro_codigo_rol, ' / negocio ', uro_codigo_neg), uro_created_by
    FROM seg.acc_uro_usuario_rol WHERE uro_created_by <> @usuarioMigracion;

    THROW 50111, 'Hay roles o asignaciones creados desde la administración (ver resultado). Anotarlos antes de seguir: este script los borraría.', 1;
END;

SELECT 'ANTES' AS momento,
       (SELECT COUNT(*) FROM seg.acc_rol_rol)         AS roles,
       (SELECT COUNT(*) FROM seg.acc_uro_usuario_rol) AS asignaciones,
       CASE WHEN @faltaColumna = 1 THEN 'Falta rol_codigo_neg' ELSE 'Ya tiene rol_codigo_neg' END AS columna;

BEGIN TRAN;

    -- 1. Columna de negocio (la tabla debe quedar vacía: los roles se reconstruyen con 03)
    IF @faltaColumna = 1
    BEGIN
        DELETE FROM seg.acc_uro_usuario_rol;
        DELETE FROM seg.acc_rol_rol;   -- cascada: acc_rpe_rol_permiso y acc_rmi_rol_migracion
        ALTER TABLE seg.acc_rol_rol ADD rol_codigo_neg INT NOT NULL;
    END;

    -- 2. Nombre único por negocio (antes, único global)
    IF OBJECT_ID(N'seg.UQ_acc_rol_rol_nombre', N'UQ') IS NOT NULL
        ALTER TABLE seg.acc_rol_rol DROP CONSTRAINT UQ_acc_rol_rol_nombre;

    -- (EXEC: la columna nueva no existe cuando se compila este bloque)
    IF OBJECT_ID(N'seg.UQ_acc_rol_rol_negocio_nombre', N'UQ') IS NULL
        EXEC (N'ALTER TABLE seg.acc_rol_rol ADD CONSTRAINT UQ_acc_rol_rol_negocio_nombre UNIQUE (rol_codigo_neg, rol_nombre)');

    IF OBJECT_ID(N'seg.UQ_acc_rol_rol_codigo_negocio', N'UQ') IS NULL
        EXEC (N'ALTER TABLE seg.acc_rol_rol ADD CONSTRAINT UQ_acc_rol_rol_codigo_negocio UNIQUE (rol_codigo, rol_codigo_neg)');

    -- 3. La asignación solo acepta roles de su mismo negocio
    IF OBJECT_ID(N'seg.FK_acc_uro_usuario_rol_rol', N'F') IS NOT NULL
        ALTER TABLE seg.acc_uro_usuario_rol DROP CONSTRAINT FK_acc_uro_usuario_rol_rol;

    IF OBJECT_ID(N'seg.FK_acc_uro_usuario_rol_rol_negocio', N'F') IS NULL
        EXEC (N'ALTER TABLE seg.acc_uro_usuario_rol ADD CONSTRAINT FK_acc_uro_usuario_rol_rol_negocio
                FOREIGN KEY (uro_codigo_rol, uro_codigo_neg) REFERENCES seg.acc_rol_rol (rol_codigo, rol_codigo_neg)');

    -- ─── Verificación ────────────────────────────────────────────────────────
    SELECT 'DESPUES' AS momento,
           CASE WHEN COL_LENGTH(N'seg.acc_rol_rol', N'rol_codigo_neg') IS NOT NULL THEN 'Sí' ELSE 'NO' END AS columna_negocio,
           CASE WHEN OBJECT_ID(N'seg.UQ_acc_rol_rol_nombre', N'UQ') IS NULL THEN 'Quitada' ELSE 'SIGUE' END AS unico_global,
           CASE WHEN OBJECT_ID(N'seg.UQ_acc_rol_rol_negocio_nombre', N'UQ') IS NOT NULL THEN 'Sí' ELSE 'NO' END AS unico_por_negocio,
           CASE WHEN OBJECT_ID(N'seg.FK_acc_uro_usuario_rol_rol_negocio', N'F') IS NOT NULL THEN 'Sí' ELSE 'NO' END AS fk_rol_negocio,
           (SELECT COUNT(*) FROM seg.acc_rol_rol)         AS roles,
           (SELECT COUNT(*) FROM seg.acc_uro_usuario_rol) AS asignaciones;

-- Revisar los resultados y ejecutar UNA de estas dos líneas. Luego correr 03 y 05.
-- COMMIT;
-- ROLLBACK;
