-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE, base sm_backoffice ███   — NO en KIO
-- 06 · Recuperar los días de la tienda 155 (06 y 08 al 13 de diciembre de 2026)
--
-- Requiere el 05 ya confirmado en KIO (la verificación previa lo revisa). Usa el SP de siempre:
-- vta.rvd_ImportarVentaRanking con @reconstruir_dia = 1 (vuelve a leer el día completo de la tienda,
-- borra sus bloques y los rearma). El 07/12 no se toca: está completo.
--
-- Por qué NO va en una transacción: cada día graba con un bloqueo exclusivo del resumen
-- (vta.rvd_GuardarDocumentos). Dentro de una transacción ese bloqueo se mantendría hasta el COMMIT y
-- frenaría la importación de TODAS las tiendas. Cada día es independiente y se puede volver a correr:
-- si la lectura de un día falla, no se borra nada (queda como estaba y el log muestra ERROR).
--
-- Cómo correrlo: ejecutar completo. Tarda ~30-40 s por día (~5 min en total).
-- Si el job de reintentos (:07 y :37) recupera alguno de estos días al mismo tiempo, no pasa nada:
-- los dos leen el día completo y el bloqueo los ordena.
--
-- Qué revisar (control al final):
--   * estado = OK en los 7 días.
--   * documentos parecido a facturas_tienda (de la consulta a la tienda del 14/12; documentos cuenta
--     facturas y reembolsos, así que puede diferir en unos pocos).
--   * venta entre ~Q60k y ~Q100k por día, propina de unos Q3k-6k, último bloque entre 21:00 y 22:30.
-- ════════════════════════════════════════════════════════════════════════════════════
USE sm_backoffice;
GO

-- ─── Verificación previa ────────────────────────────────────────────────────────────
-- ¿El SP de KIO ya tiene el hint del 05? (SQL dinámico: si KIO no responde, el error se atrapa aquí)
DECLARE @kio_con_hash BIT;
BEGIN TRY
    EXEC sp_executesql
        N'SELECT @hash = tiene_hash_join
          FROM OPENQUERY([10.138.58.142], ''SELECT CASE WHEN m.definition LIKE ''''%OPTION (HASH JOIN)%'''' THEN 1 ELSE 0 END AS tiene_hash_join
              FROM sm_pos.sys.sql_modules m
              JOIN sm_pos.sys.objects o ON o.object_id = m.object_id
              WHERE o.name = ''''SP_ObtenerVentaRankingGT'''''')',
        N'@hash BIT OUTPUT', @hash = @kio_con_hash OUTPUT;
END TRY
BEGIN CATCH
    SET @kio_con_hash = NULL;
END CATCH;

DECLARE @error NVARCHAR(400) =
    CASE
        WHEN @@TRANCOUNT > 0
            THEN N'Hay una transacción abierta en esta ventana: cerrarla (COMMIT/ROLLBACK) antes de seguir'
        WHEN OBJECT_ID('vta.rvd_ImportarVentaRanking', 'P') IS NULL
            THEN N'No existe vta.rvd_ImportarVentaRanking'
        WHEN @kio_con_hash IS NULL
            THEN N'No se pudo revisar dbo.SP_ObtenerVentaRankingGT en KIO'
        WHEN @kio_con_hash = 0
            THEN N'Falta el 05 (o su COMMIT) en KIO: SP_ObtenerVentaRankingGT no tiene OPTION (HASH JOIN)'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

-- ─── Recuperación: un día a la vez ──────────────────────────────────────────────────
DECLARE @inicio DATETIME2(0) = SYSDATETIME();

EXEC vta.rvd_ImportarVentaRanking @fecha = '20261213', @tienda_filtro = 155, @reconstruir_dia = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20261212', @tienda_filtro = 155, @reconstruir_dia = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20261211', @tienda_filtro = 155, @reconstruir_dia = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20261210', @tienda_filtro = 155, @reconstruir_dia = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20261209', @tienda_filtro = 155, @reconstruir_dia = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20261208', @tienda_filtro = 155, @reconstruir_dia = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20261206', @tienda_filtro = 155, @reconstruir_dia = 1;

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- facturas_tienda: DBFISCAL_GT.dbo.Invoice de la 155 consultada el 14/12/2026 (sin anuladas).
SELECT d.dia, l.lik_estado AS estado, l.lik_documentos_leidos AS documentos, d.facturas_tienda,
       l.lik_segundos AS segundos, r.venta, r.propina, r.ultimo_bloque,
       LEFT(l.lik_mensaje, 120) AS mensaje
FROM (VALUES ('2026-12-06', 1033), ('2026-12-08', 808), ('2026-12-09', 839), ('2026-12-10', 871),
             ('2026-12-11', 984), ('2026-12-12', 1108), ('2026-12-13', 1076)) d (dia, facturas_tienda)
OUTER APPLY (
    SELECT TOP 1 x.lik_estado, x.lik_documentos_leidos, x.lik_segundos, x.lik_mensaje
    FROM vta.rvt_lik_log_importacion_kio x
    WHERE x.lik_codigo_tie = 155 AND x.lik_fecha_negocio = d.dia AND x.lik_ejecucion >= @inicio
    ORDER BY x.lik_id DESC
) l
OUTER APPLY (
    SELECT SUM(v.rvd_venta_sin_iva) AS venta, SUM(v.rvd_propina) AS propina, MAX(v.rvd_bloque) AS ultimo_bloque
    FROM vta.vw_rvd_resumen_ultimo_bloque v
    WHERE v.rvd_codigo_tie = 155 AND v.rvd_fecha = d.dia
) r
ORDER BY d.dia;

-- Integridad: un solo último bloque por día. 0 filas.
SELECT rvd_fecha
FROM vta.rvt_rvd_resumen_venta_diaria
WHERE rvd_codigo_tie = 155 AND rvd_fecha BETWEEN '2026-12-06' AND '2026-12-13' AND rvd_ultimo_bloque = 1
GROUP BY rvd_fecha
HAVING COUNT(DISTINCT rvd_bloque) <> 1;
GO

SET NOEXEC OFF;
GO
