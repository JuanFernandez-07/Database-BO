-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN KIO (10.138.58.142), base sm_pos ███   — NO en Azure
-- 08 · Eliminar SP_ObtenerVentaItemRanking (02): lo reemplazó SP_ObtenerVentaItemCheckRanking (06)
--
-- Por qué: desde el 07 la categoría se arma por check y el job llama a SP_ObtenerVentaItemCheckRanking.
-- El del 02 (venta del día por producto, sin check) ya no lo usa nada.
--
-- SOLO DESPUÉS DEL COMMIT DEL 07. Si se borra antes, el job (que todavía usa el del 02) deja todas las
-- tiendas en ERROR. Antes de correrlo, confirmar EN AZURE (sm_backoffice) que nada lo usa: debe dar 0 filas.
--   SELECT OBJECT_SCHEMA_NAME(object_id) + '.' + OBJECT_NAME(object_id) AS objeto
--   FROM sys.sql_modules
--   WHERE definition LIKE N'%SP_ObtenerVentaItemRanking%';
--
-- Volver atrás: correr otra vez el 02 (lo recrea igual). Lo necesita el 03 si alguna vez se vuelve a la
-- mezcla del día.
--
-- Cómo correrlo:
--   1. Ventana NUEVA en KIO, base sm_pos. Ejecutar completo: corre en transacción y NO confirma solo.
--   2. Revisar el control: sp_anterior_existe = 0, sp_nuevo_existe = 1 y transaccion_abierta = 1.
--   3. En LA MISMA ventana: COMMIT TRANSACTION; enseguida.
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_pos;
GO
SET XACT_ABORT ON;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
-- En KIO nada más debe usarlo, y el SP que lo reemplaza debe existir. (Sin STRING_AGG: sirve en
-- cualquier versión de SQL Server.)
DECLARE @otros_usos NVARCHAR(4000) = (
    SELECT TOP (1) OBJECT_SCHEMA_NAME(m.object_id) + N'.' + OBJECT_NAME(m.object_id)
    FROM sys.sql_modules m
    WHERE m.definition LIKE N'%SP_ObtenerVentaItemRanking%'
      AND m.object_id <> ISNULL(OBJECT_ID(N'dbo.SP_ObtenerVentaItemRanking'), 0)
    ORDER BY 1);

DECLARE @error NVARCHAR(4000) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN DB_NAME() <> N'sm_pos'
            THEN N'La ventana no está en la base sm_pos de KIO'
        WHEN OBJECT_ID(N'dbo.SP_ObtenerVentaRankingGT', N'P') IS NULL
            THEN N'No existe dbo.SP_ObtenerVentaRankingGT: esta no es la base sm_pos de KIO'
        WHEN OBJECT_ID(N'dbo.SP_ObtenerVentaItemCheckRanking', N'P') IS NULL
            THEN N'No existe dbo.SP_ObtenerVentaItemCheckRanking: correr y confirmar el 06 (y el 07 en Azure) antes'
        WHEN @otros_usos IS NOT NULL
            THEN N'Un objeto de KIO todavía lo usa (puede haber más): ' + @otros_usos
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

DROP PROCEDURE IF EXISTS dbo.SP_ObtenerVentaItemRanking;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: sp_anterior_existe = 0, sp_nuevo_existe = 1 y transaccion_abierta = 1 → COMMIT TRANSACTION;
SELECT
    CASE WHEN OBJECT_ID(N'dbo.SP_ObtenerVentaItemRanking', N'P')      IS NOT NULL THEN 1 ELSE 0 END AS sp_anterior_existe,
    CASE WHEN OBJECT_ID(N'dbo.SP_ObtenerVentaItemCheckRanking', N'P') IS NOT NULL THEN 1 ELSE 0 END AS sp_nuevo_existe,
    @@TRANCOUNT AS transaccion_abierta;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0
