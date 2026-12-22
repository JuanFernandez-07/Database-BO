-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE, base sm_backoffice ███
-- 08 · Fechas especiales: activar el resto de diciembre (14 al 30) para GT, SV y USA
--
-- Ya existen y no se tocan: 13 (13 de diciembre), 24 (Nochebuena) y 31 (Fin de Año).
-- Cada fecha activa aparece en el selector del Ranking: TY = ese día de 2026, LY = el mismo día de 2025.
-- Si el día aún no llega, el Ranking lo muestra con venta en 0.
-- Los nombres están en la lista de abajo: se pueden cambiar antes de correrlo.
--
-- Cómo correrlo:
--   1. Ejecutar completo: corre en transacción y NO confirma solo.
--   2. Revisar el control: 57 fechas activas en diciembre (19 días x 3 negocios), transaccion_abierta = 1.
--   3. En LA MISMA ventana: COMMIT TRANSACTION; (o ROLLBACK TRANSACTION;).
-- Idempotente: inserta las que falten y activa las que estén inactivas (sin cambiarles el nombre).
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_backoffice;
GO
SET XACT_ABORT ON;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
IF @@TRANCOUNT > 0 OR OBJECT_ID('vta.rvt_fes_fecha_especial', 'U') IS NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: hay una transacción abierta en esta ventana o no existe vta.rvt_fes_fecha_especial. No se ejecutó nada.', 16, 1);
    SET NOEXEC ON;
END;
GO

BEGIN TRANSACTION;
GO

-- ─── Fechas a activar (nombre que se muestra en el selector) ────────────────────────
DECLARE @dias TABLE (dia TINYINT PRIMARY KEY, nombre NVARCHAR(100) NOT NULL);
INSERT INTO @dias (dia, nombre) VALUES
    (14, N'14 de diciembre'), (15, N'15 de diciembre'), (16, N'16 de diciembre'), (17, N'17 de diciembre'),
    (18, N'18 de diciembre'), (19, N'19 de diciembre'), (20, N'20 de diciembre'), (21, N'21 de diciembre'),
    (22, N'22 de diciembre'), (23, N'23 de diciembre'),
    (25, N'Navidad'),
    (26, N'26 de diciembre'), (27, N'27 de diciembre'), (28, N'28 de diciembre'), (29, N'29 de diciembre'),
    (30, N'30 de diciembre');

-- 1. Insertar las que no existen (negocios 1 GT, 2 SV y 3 USA)
INSERT INTO vta.rvt_fes_fecha_especial (fes_codigo_neg, fes_mes, fes_dia, fes_nombre, fes_estado)
SELECT n.neg, 12, d.dia, d.nombre, 1
FROM @dias d
CROSS JOIN (VALUES (1), (2), (3)) n (neg)
WHERE NOT EXISTS (
    SELECT 1 FROM vta.rvt_fes_fecha_especial f
    WHERE f.fes_codigo_neg = n.neg AND f.fes_mes = 12 AND f.fes_dia = d.dia);

-- 2. Activar las que existan inactivas (no se cambia su nombre)
UPDATE f
SET f.fes_estado = 1
FROM vta.rvt_fes_fecha_especial f
JOIN @dias d ON d.dia = f.fes_dia
WHERE f.fes_mes = 12
  AND f.fes_codigo_neg IN (1, 2, 3)
  AND f.fes_estado = 0;
GO

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Esperado: fechas_activas = 57 y transaccion_abierta = 1 → COMMIT TRANSACTION;
SELECT COUNT(*) AS fechas_activas, @@TRANCOUNT AS transaccion_abierta
FROM vta.rvt_fes_fecha_especial
WHERE fes_mes = 12 AND fes_dia >= 13 AND fes_codigo_neg IN (1, 2, 3) AND fes_estado = 1;

SELECT fes_dia AS dia, fes_nombre AS nombre,
       SUM(CASE WHEN fes_estado = 1 THEN 1 ELSE 0 END) AS negocios_activos
FROM vta.rvt_fes_fecha_especial
WHERE fes_mes = 12 AND fes_codigo_neg IN (1, 2, 3)
GROUP BY fes_dia, fes_nombre
ORDER BY fes_dia;
GO

SET NOEXEC OFF;
GO

-- COMMIT TRANSACTION;
-- ROLLBACK TRANSACTION;
-- SELECT @@TRANCOUNT;   -- debe dar 0
