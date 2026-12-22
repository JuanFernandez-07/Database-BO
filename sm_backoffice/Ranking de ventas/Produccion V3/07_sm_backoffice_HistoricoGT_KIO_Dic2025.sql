-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN AZURE, base sm_backoffice ███   — NO en KIO
-- 07 · LY de GT (negocio 1): 15 al 23 y 26 al 30 de diciembre de 2025, por KIO
--
-- Para comparar (LY) esos días de diciembre de 2026. Ya cargados y NO se tocan: 13, 14, 24, 25 y 31/12/2025.
-- Usa el SP de siempre: vta.rvd_ImportarVentaRanking con @historico = 1 (permite fechas antes del corte
-- de KIO) y @reconstruir_dia = 1. Las tiendas GT guardan su historia desde ~oct 2025.
-- Requiere el 05 en KIO (la verificación lo revisa): sin él, la lectura de la 155 se cuelga.
--
-- Por qué NO va en una transacción: cada tienda graba con un bloqueo exclusivo del resumen
-- (vta.rvd_GuardarDocumentos). Dentro de una transacción ese bloqueo se mantendría hasta el COMMIT y
-- frenaría la importación de TODAS las tiendas. Cada día es independiente y se puede volver a correr.
-- Una tienda sin datos (SIN_DATOS) o con error (ERROR) no borra nada.
--
-- Cómo correrlo: ejecutar completo. ~4-6 min por día (~75 tiendas), ~1 a 1.5 h en total.
-- Va en orden de fecha: el 15/12 primero (mañana la pantalla compara contra ese día).
-- Por partes: comentar las líneas EXEC de los días que no se quieran correr; se puede repetir.
--
-- Qué revisar (control al final):
--   A. Por día: casi todas las tiendas OK (referencia: 13/12/2025 quedó con 66 tiendas con venta).
--   B. Tiendas que no quedaron OK: si "tiene_24_o_31" = Sí, la tienda sí operaba en dic-2025 y su LY
--      se puede completar desde ALOHA on premise. Si = No, probablemente abrió después.
--   C. Integridad: 0 filas.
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
            THEN N'Falta el 05 en KIO: SP_ObtenerVentaRankingGT no tiene OPTION (HASH JOIN)'
    END;

IF @error IS NOT NULL
BEGIN
    RAISERROR(N'Verificación previa fallida: %s. No se ejecutó nada.', 16, 1, @error);
    SET NOEXEC ON;
END;
GO

-- ─── Carga: un día a la vez, solo GT ────────────────────────────────────────────────
DECLARE @inicio DATETIME2(0) = SYSDATETIME();

EXEC vta.rvd_ImportarVentaRanking @fecha = '20251215', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251216', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251217', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251218', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251219', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251220', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251221', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251222', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251223', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251226', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251227', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251228', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251229', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;
EXEC vta.rvd_ImportarVentaRanking @fecha = '20251230', @negocio_filtro = 1, @reconstruir_dia = 1, @historico = 1;

-- ─── Control ────────────────────────────────────────────────────────────────────────
-- Lo que registró esta corrida (solo fechas de 2025: el job de cada 15 min graba las de hoy).
DROP TABLE IF EXISTS #corrida;
SELECT lik_fecha_negocio AS dia, lik_codigo_tie AS tienda, lik_estado AS estado,
       lik_segundos AS segundos, lik_mensaje AS mensaje
INTO #corrida
FROM vta.rvt_lik_log_importacion_kio
WHERE lik_ejecucion >= @inicio
  AND lik_fecha_negocio BETWEEN '2025-12-15' AND '2025-12-30';

-- A. Por día
SELECT c.dia,
       SUM(CASE WHEN c.estado = 'OK' THEN 1 ELSE 0 END)        AS ok,
       SUM(CASE WHEN c.estado = 'SIN_DATOS' THEN 1 ELSE 0 END) AS sin_datos,
       SUM(CASE WHEN c.estado = 'ERROR' THEN 1 ELSE 0 END)     AS error,
       CAST(SUM(c.segundos) / 60.0 AS DECIMAL(6, 1))           AS minutos,
       SUM(v.venta)                                            AS venta_gt_sin_iva
FROM #corrida c
OUTER APPLY (
    SELECT SUM(r.rvd_venta_sin_iva) AS venta
    FROM vta.vw_rvd_resumen_ultimo_bloque r
    WHERE r.rvd_fecha = c.dia AND r.rvd_codigo_tie = c.tienda
) v
GROUP BY c.dia
ORDER BY c.dia;

-- B. Tiendas que no quedaron OK en algún día
SELECT c.tienda,
       SUM(CASE WHEN c.estado = 'SIN_DATOS' THEN 1 ELSE 0 END) AS dias_sin_datos,
       SUM(CASE WHEN c.estado = 'ERROR' THEN 1 ELSE 0 END)     AS dias_error,
       CASE WHEN EXISTS (SELECT 1 FROM vta.vw_rvd_resumen_ultimo_bloque r
                         WHERE r.rvd_codigo_tie = c.tienda AND r.rvd_fecha IN ('2025-12-24', '2025-12-31'))
            THEN 'Sí' ELSE 'No' END                              AS tiene_24_o_31,
       MAX(LEFT(c.mensaje, 120))                               AS mensaje
FROM #corrida c
GROUP BY c.tienda
HAVING SUM(CASE WHEN c.estado <> 'OK' THEN 1 ELSE 0 END) > 0
ORDER BY tiene_24_o_31 DESC, c.tienda;

-- C. Integridad: un solo último bloque por día y tienda. 0 filas.
SELECT z.rvd_fecha, z.rvd_codigo_tie
FROM vta.rvt_rvd_resumen_venta_diaria z
JOIN (SELECT DISTINCT tienda FROM #corrida) t ON t.tienda = z.rvd_codigo_tie
WHERE z.rvd_fecha BETWEEN '2025-12-15' AND '2025-12-30' AND z.rvd_ultimo_bloque = 1
GROUP BY z.rvd_fecha, z.rvd_codigo_tie
HAVING COUNT(DISTINCT z.rvd_bloque) <> 1;
GO

SET NOEXEC OFF;
GO
