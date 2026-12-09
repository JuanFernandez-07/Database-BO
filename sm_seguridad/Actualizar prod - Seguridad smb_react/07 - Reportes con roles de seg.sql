-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE, base sm_reportes ███   (lee sm_seguridad, mismo servidor)   (PROD 07 de 07)
-- Reportes de smb_react: rep.r_reporte_rol pasa de códigos de rol de sct a códigos de rol de seg
-- ════════════════════════════════════════════════════════════════════════════════════
-- Requiere 01 a 06 confirmados en sm_seguridad (seg.acc_rmi_rol_migracion con datos).
-- Solo toca rep.r_reporte_rol del sistema 1000 (smb_react); nadie más lo lee.
--
-- ¡COMMIT SOLO EN LA VENTANA DEL DEPLOY! La API de prod actual filtra con códigos de rol de sct:
-- si este script se confirma antes de publicar el smb_net nuevo, los usuarios ven reportes de OTRO
-- rol (los números se solapan). Para validar antes del deploy: correrlo y hacer ROLLBACK.
-- Si antes del deploy se vuelve a correr 05 (para refrescar la migración), este va DESPUÉS del 05 final.
--
-- Qué hace:
--   1. Traduce id_rol: (id_negocio, rol de sct) → rol de seg, con seg.acc_rmi_rol_migracion.
--      Ej.: "Sistemas" del negocio 1 era el 1 en sct y ahora es el 2 en seg → id_rol 1 pasa a 2.
--      Es un solo UPDATE con JOIN: cada fila se traduce desde su valor ORIGINAL, aunque los códigos
--      viejos y nuevos se solapen (no hay traducciones en cadena 1→2→3).
--   2. ELIMINA las filas sin rol equivalente en seg (si se quedaran, su número apuntaría a OTRO rol
--      de seg). Antes de eliminarlas se listan con el motivo.
--
-- Idempotente: al confirmar deja la marca 'roles_migrados_a_seg' (extended property) en
-- rep.r_reporte_rol. Si la marca existe, el script no hace nada: volver a traducir tomaría los
-- códigos de seg como si fueran de sct.
-- Después de confirmarlo NO se vuelve a correr el 05: los códigos de seg cambiarían y estos
-- reportes ya no se podrían volver a traducir (no hay respaldo de los códigos de sct).
--
-- Validaciones (por usuario; "ver un reporte" = lo que devuelve GET /api/reportes):
--   A.  Pierde (debe salir VACÍA): reportes que hoy ve por un rol que tiene en ESE negocio y después no.
--   A2. Gana   (debe salir VACÍA): reportes que después ve y hoy no.
--   B.  Informativa: reportes que hoy ve solo por el cruce rol/negocio (la API actual filtra rol y
--       negocio por separado: el rol X de un negocio le da el reporte asignado al rol X de otro).
--
-- Transacción sin COMMIT automático.

USE sm_reportes;
GO
SET XACT_ABORT ON;
SET NOCOUNT ON;

DECLARE @sistema INT     = 1000;
DECLARE @marca   SYSNAME = N'roles_migrados_a_seg';

IF EXISTS (SELECT 1 FROM sys.extended_properties
           WHERE class = 1 AND major_id = OBJECT_ID(N'rep.r_reporte_rol') AND minor_id = 0 AND name = @marca)
BEGIN
    SELECT N'YA MIGRADO: rep.r_reporte_rol ya usa códigos de rol de seg. No se hizo nada.' AS aviso,
           CAST(value AS NVARCHAR(200)) AS migrado
    FROM sys.extended_properties
    WHERE class = 1 AND major_id = OBJECT_ID(N'rep.r_reporte_rol') AND minor_id = 0 AND name = @marca;
    RETURN;
END;

IF NOT EXISTS (SELECT 1 FROM sm_seguridad.seg.acc_rmi_rol_migracion)
    THROW 50080, 'seg.acc_rmi_rol_migracion está vacía: correr y confirmar primero la migración de roles en sm_seguridad.', 1;

DROP TABLE IF EXISTS #mapa;
DROP TABLE IF EXISTS #usuNeg;
DROP TABLE IF EXISTS #antes;
DROP TABLE IF EXISTS #antesEstricto;
DROP TABLE IF EXISTS #despues;

-- (negocio, rol de sct) → rol de seg. COLLATE DATABASE_DEFAULT: tempdb puede tener otra collation.
CREATE TABLE #mapa (
    neg     INT          NOT NULL,
    rol_sct VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
    rol_seg INT          NOT NULL,
    PRIMARY KEY (neg, rol_sct)
);
INSERT INTO #mapa (neg, rol_sct, rol_seg)
SELECT rmi_codigo_neg, rmi_codigo_rol_anterior, rmi_codigo_rol
FROM sm_seguridad.seg.acc_rmi_rol_migracion;

-- Negocios de cada usuario activo (por sus tiendas activas): igual que la API.
CREATE TABLE #usuNeg (
    usu VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
    neg INT          NOT NULL,
    PRIMARY KEY (usu, neg)
);
INSERT INTO #usuNeg (usu, neg)
SELECT DISTINCT uti.uti_codigo_usu, uti.uti_codigo_neg
FROM sm_seguridad.sct.seg_uti_usuario_tienda uti
JOIN sm_seguridad.sct.seg_usu_usuario u ON u.usu_codigo = uti.uti_codigo_usu AND u.usu_estado = 1
WHERE uti.uti_estado = 1;

CREATE TABLE #antes         (usu VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL, rep INT NOT NULL, PRIMARY KEY (usu, rep));
CREATE TABLE #antesEstricto (usu VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL, rep INT NOT NULL, PRIMARY KEY (usu, rep));
CREATE TABLE #despues       (usu VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL, rep INT NOT NULL, PRIMARY KEY (usu, rep));

BEGIN TRAN;

    -- ─── 0. Foto de HOY (antes de cambiar nada) ──────────────────────────────
    -- Hoy: rol de sct activo en CUALQUIER negocio + reporte asignado a ese código en un negocio del usuario.
    INSERT INTO #antes (usu, rep)
    SELECT DISTINCT n.usu, rr.id_reporte
    FROM rep.r_reporte_rol rr
    JOIN sm_seguridad.sct.seg_uro_usuario_rol uro
         ON uro.uro_codigo_rol COLLATE DATABASE_DEFAULT = CAST(rr.id_rol AS VARCHAR(100)) COLLATE DATABASE_DEFAULT
        AND uro.uro_estado = 1
    JOIN #usuNeg n ON n.usu = uro.uro_codigo_usu COLLATE DATABASE_DEFAULT AND n.neg = rr.id_negocio
    WHERE rr.id_sistema = @sistema;

    -- Lo mismo, pero con el rol en ESE negocio (lo que debe conservarse).
    INSERT INTO #antesEstricto (usu, rep)
    SELECT DISTINCT n.usu, rr.id_reporte
    FROM rep.r_reporte_rol rr
    JOIN sm_seguridad.sct.seg_uro_usuario_rol uro
         ON uro.uro_codigo_rol COLLATE DATABASE_DEFAULT = CAST(rr.id_rol AS VARCHAR(100)) COLLATE DATABASE_DEFAULT
        AND uro.uro_codigo_neg = rr.id_negocio
        AND uro.uro_estado = 1
    JOIN #usuNeg n ON n.usu = uro.uro_codigo_usu COLLATE DATABASE_DEFAULT AND n.neg = rr.id_negocio
    WHERE rr.id_sistema = @sistema;

    -- ─── 1. Filas sin rol equivalente en seg: se listan y se eliminan ────────
    SELECT N'SIN ROL EN SEG - se elimina' AS accion,
           rr.id_reporte, r.nombre AS reporte, rr.id_negocio, rr.id_rol AS id_rol_sct,
           sr.rol_nombre,
           CASE
               WHEN sr.rol_codigo IS NULL    THEN N'El rol no existe en sct para ese negocio'
               WHEN ISNULL(sr.rol_estado, 0) <> 1 THEN N'Rol inactivo en sct (no se migró)'
               ELSE N'Rol sin pantallas de smb_react (no se migró)'
           END AS motivo,
           (SELECT COUNT(*) FROM sm_seguridad.sct.seg_uro_usuario_rol u
            WHERE u.uro_codigo_neg = rr.id_negocio
              AND u.uro_codigo_rol COLLATE DATABASE_DEFAULT = CAST(rr.id_rol AS VARCHAR(100)) COLLATE DATABASE_DEFAULT
              AND u.uro_estado = 1) AS usuarios_con_ese_rol
    FROM rep.r_reporte_rol rr
    LEFT JOIN rep.r_reporte r ON r.id_sistema = rr.id_sistema AND r.id_reporte = rr.id_reporte
    LEFT JOIN sm_seguridad.sct.seg_rol sr
           ON sr.rol_codigo_neg = rr.id_negocio
          AND sr.rol_codigo COLLATE DATABASE_DEFAULT = CAST(rr.id_rol AS VARCHAR(100)) COLLATE DATABASE_DEFAULT
    WHERE rr.id_sistema = @sistema
      AND NOT EXISTS (SELECT 1 FROM #mapa m
                      WHERE m.neg = rr.id_negocio
                        AND m.rol_sct = CAST(rr.id_rol AS VARCHAR(100)) COLLATE DATABASE_DEFAULT)
    ORDER BY rr.id_negocio, rr.id_rol, rr.id_reporte;

    DELETE rr
    FROM rep.r_reporte_rol rr
    WHERE rr.id_sistema = @sistema
      AND NOT EXISTS (SELECT 1 FROM #mapa m
                      WHERE m.neg = rr.id_negocio
                        AND m.rol_sct = CAST(rr.id_rol AS VARCHAR(100)) COLLATE DATABASE_DEFAULT);

    DECLARE @eliminadas INT = @@ROWCOUNT;

    -- ─── 2. Traducción: id viejo (sct) → id nuevo (seg), en un solo UPDATE ───
    UPDATE rr
    SET rr.id_rol = m.rol_seg
    FROM rep.r_reporte_rol rr
    JOIN #mapa m ON m.neg = rr.id_negocio
                AND m.rol_sct = CAST(rr.id_rol AS VARCHAR(100)) COLLATE DATABASE_DEFAULT
    WHERE rr.id_sistema = @sistema;

    DECLARE @traducidas INT = @@ROWCOUNT;

    -- ─── 3. Marca de "ya migrado" (se deshace con el ROLLBACK) ───────────────
    DECLARE @valorMarca NVARCHAR(200) = CONCAT(N'Migrado a roles de seg el ', CONVERT(NVARCHAR(19), GETDATE(), 120));
    EXEC sys.sp_addextendedproperty
        @name = @marca, @value = @valorMarca,
        @level0type = N'SCHEMA', @level0name = N'rep',
        @level1type = N'TABLE',  @level1name = N'r_reporte_rol';

    -- ─── 4. Foto de DESPUÉS (cómo filtrará la API nueva) ─────────────────────
    -- Rol de seg activo y asignación activa + reporte asignado a ese rol en un negocio del usuario.
    INSERT INTO #despues (usu, rep)
    SELECT DISTINCT n.usu, rr.id_reporte
    FROM rep.r_reporte_rol rr
    JOIN sm_seguridad.seg.acc_uro_usuario_rol uro ON uro.uro_codigo_rol = rr.id_rol AND uro.uro_estado = 1
    JOIN sm_seguridad.seg.acc_rol_rol rol          ON rol.rol_codigo = uro.uro_codigo_rol AND rol.rol_estado = 1
    JOIN #usuNeg n ON n.usu = uro.uro_codigo_usu COLLATE DATABASE_DEFAULT AND n.neg = rr.id_negocio
    WHERE rr.id_sistema = @sistema;

    -- ════════════════════════════════════════════════════════════════════════
    -- RESUMEN Y VALIDACIONES
    -- ════════════════════════════════════════════════════════════════════════
    SELECT N'RESUMEN' AS seccion,
           @traducidas AS filas_traducidas,
           @eliminadas AS filas_eliminadas_sin_rol,
           (SELECT COUNT(DISTINCT usu) FROM #antes)   AS usuarios_con_reportes_hoy,
           (SELECT COUNT(DISTINCT usu) FROM #despues) AS usuarios_con_reportes_despues,
           (SELECT COUNT(*) FROM (SELECT usu, rep FROM #antesEstricto EXCEPT SELECT usu, rep FROM #despues) x) AS pierde_DEBE_SER_0,
           (SELECT COUNT(*) FROM (SELECT usu, rep FROM #despues EXCEPT SELECT usu, rep FROM #antes) x)         AS gana_DEBE_SER_0;

    -- A. Pierde (debe salir VACÍA)
    SELECT N'A. PIERDE - debe salir vacía' AS validacion, x.usu, x.rep AS id_reporte, r.nombre AS reporte
    FROM (SELECT usu, rep FROM #antesEstricto EXCEPT SELECT usu, rep FROM #despues) x
    LEFT JOIN rep.r_reporte r ON r.id_sistema = @sistema AND r.id_reporte = x.rep
    ORDER BY x.usu, r.nombre;

    -- A2. Gana (debe salir VACÍA)
    SELECT N'A2. GANA - debe salir vacía' AS validacion, x.usu, x.rep AS id_reporte, r.nombre AS reporte
    FROM (SELECT usu, rep FROM #despues EXCEPT SELECT usu, rep FROM #antes) x
    LEFT JOIN rep.r_reporte r ON r.id_sistema = @sistema AND r.id_reporte = x.rep
    ORDER BY x.usu, r.nombre;

    -- B. Informativa: hoy lo ve solo por el cruce rol/negocio; con roles de seg deja de verlo.
    SELECT N'B. INFORMATIVO - lo ve hoy por cruce rol/negocio' AS validacion, x.usu, x.rep AS id_reporte, r.nombre AS reporte
    FROM (SELECT usu, rep FROM #antes
          EXCEPT SELECT usu, rep FROM #antesEstricto
          EXCEPT SELECT usu, rep FROM #despues) x
    LEFT JOIN rep.r_reporte r ON r.id_sistema = @sistema AND r.id_reporte = x.rep
    ORDER BY x.usu, r.nombre;

-- Revisar los resultados y ejecutar UNA de estas dos líneas:
-- COMMIT;
-- ROLLBACK;
GO


-- ─── Después de COMMIT/ROLLBACK: confirmar que no quedó ninguna transacción abierta ───
SELECT s.session_id, s.login_name, s.host_name, s.program_name,
       t.transaction_begin_time, DB_NAME(dt.database_id) AS base,
       r.blocking_session_id
FROM sys.dm_tran_session_transactions st
JOIN sys.dm_tran_active_transactions t    ON t.transaction_id = st.transaction_id
JOIN sys.dm_tran_database_transactions dt ON dt.transaction_id = st.transaction_id
JOIN sys.dm_exec_sessions s               ON s.session_id = st.session_id
LEFT JOIN sys.dm_exec_requests r          ON r.session_id = st.session_id
WHERE DB_NAME(dt.database_id) = 'sm_reportes'
ORDER BY t.transaction_begin_time;
