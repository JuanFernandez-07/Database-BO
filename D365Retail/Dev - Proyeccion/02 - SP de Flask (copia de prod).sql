-- ════════════════════════════════════════════════════════════════════════════════════
-- ███ SE CORRE EN UAT: Azure SQL, base D365Retail_UAT ███   (DEV 02 de 02)
-- Copia de los 2 SP que usa Flask import en producción, SIN CAMBIOS de lógica
-- ════════════════════════════════════════════════════════════════════════════════════
-- Para que UAT se comporte igual que prod:
--   dbo.IFC_Pr_InsertaProyYDistribucion_v2    Envía a 365 un TIPO + fecha: crea los traslados en
--                                             InventTransferOrder / InventTransferLine y marca ESTATUS = 1.
--   dbo.IFC_Pr_MuestraDetalleDistribucione_v3 Listado de "Ver carga actual" de Flask (últimos 10 días).
--
-- El texto se tomó de sys.sql_modules de prod (11/12/2026). Solo se restauraron los saltos de línea
-- (la grilla de SSMS los convierte en espacios); la lógica es la misma, incluidos los comentarios.
-- smb_net llama a IFC_Pr_InsertaProyYDistribucion_v2 tal cual para enviar a 365, igual que Flask.
--
-- Requiere el 01 confirmado. Idempotente (CREATE OR ALTER).
-- Transacción sin COMMIT automático. Azure SQL no permite USE: conectarse a D365Retail_UAT.

SET XACT_ABORT ON;
SET NOCOUNT ON;

IF DB_NAME() NOT LIKE N'D365Retail%'
    THROW 50000, 'Conectarse a la base D365Retail_UAT antes de correr este script.', 1;
IF OBJECT_ID(N'dbo.IFC_Distribuciones_v2', N'U') IS NULL
    THROW 50001, 'Falta dbo.IFC_Distribuciones_v2: correr y confirmar primero el script 01.', 1;

BEGIN TRANSACTION;
GO

CREATE OR ALTER PROCEDURE [dbo].[IFC_Pr_InsertaProyYDistribucion_v2]
(
@Tipo nvarchar(100) = '',
@FechaCarga date = '',
@DataAreaId nvarchar(10) = 'LPN'
)
as
--declare
--@Tipo nvarchar(100) = '',
--@FechaCarga date = '',
--@DataAreaId nvarchar(10) = 'LPN'
--set @Tipo = 'Galletas'

If @FechaCarga = ''
begin
set @FechaCarga = dateadd(dd,+3,getdate())
end

create table #Tabla
(
Tienda nvarchar(30),
TiendaD365 nvarchar(30),
Fecha datetime,
BodegaD365 nvarchar(30),
ItemId nvarchar(20),
Cantidad int,
Estado int,
Tipo nvarchar(100)
)

if @Tipo = ''
Begin
		insert into #Tabla
		select
			a.CODIGO_TIENDA,
			'' TiendaD365,
			a.FECHA,
			'' bodega,
			a.CODIGO_ART,
			sum(a.cantidad) cantidad ,
			0,
			a.TIPO
		from   IFC_Distribuciones_v2 a --proydistd365$
		where a.cantidad > 0 and cast(a.fecha as date) = @FechaCarga and a.ESTATUS = 0
		group by
		a.CODIGO_TIENDA,
		a.fecha,
		a.CODIGO_ART,
		a.TIPO
end
else
begin
		insert into #Tabla
		select
			a.CODIGO_TIENDA,
			'' TiendaD365,
			a.FECHA,
			'' bodega,
			a.CODIGO_ART,
			sum(a.cantidad) cantidad ,
			0,
			a.TIPO
		from   IFC_Distribuciones_v2 a --proydistd365$
		where a.cantidad > 0 and cast(a.fecha as date) = @FechaCarga and a.TIPO = @Tipo and a.ESTATUS = 0
		group by
		a.CODIGO_TIENDA,
		a.fecha,
		a.CODIGO_ART,
		a.TIPO
end

update a
set a.TiendaD365 = (select b.STORENUMBER from [dbo].[ISSRetailStores] b where b.ISSRETSTOREID = a.Tienda)
from #Tabla a

declare @Bodega as table
(
Itemid nvarchar(20),
TransferId nvarchar(20),
Bodega nvarchar(10),
Itemgroup nvarchar(10),
SalesUnit nvarchar(10),
ItemName nvarchar(60)
)

--exec [AZURED365].[D365Retail].[dbo].[PdoSgd_Pr_ProyDistD365]
insert into @Bodega (Itemid,TransferId,Bodega,Itemgroup,SalesUnit,ItemName)
select * from /*[AZURED365].[D365Retail].*/[dbo].InformacionBodegaProducto

update a set a.BodegaD365 = isnull(b.Bodega,'CENDIS')
from #tabla a
	inner join @Bodega b on b.Itemid collate SQL_Latin1_General_CP1_CI_AS = a.ItemId

update a set a.BodegaD365 = 'CENDIS'
from #tabla a
where a.BodegaD365 = ''

declare @Encabezado as table
(
	id int identity,
	[TransferId] [nvarchar](20) NOT NULL,
	[ShipDate] [smalldatetime] NOT NULL,
	[FromLocationId] [nvarchar](10) NULL,
	[ToLocationId] [nvarchar](10) NULL,
	[TransferStatus] [tinyint] NULL,
	[RelatedTransferId] [nvarchar](20) NULL,
	[Description] [nvarchar](60) NULL,
	Estado int
)

create table #Detalle
(
	[TransferId] [nvarchar](20) NOT NULL,
	[Line] [int] identity,
	[ShipDate] [smalldatetime] NOT NULL,
	[ItemId] [nvarchar](20) NOT NULL,
	[StyleId] [nvarchar](10) NULL,
	[ColorId] [nvarchar](10) NULL,
	[SizeId] [nvarchar](10) NULL,
	[ItemName] [nvarchar](60) NOT NULL,
	[ItemGroup] [nvarchar](10) NOT NULL,
	[QtySales] [decimal](18, 6) NOT NULL,
	[UnitIdSales] [nvarchar](10) NOT NULL--,
)

insert into @Encabezado
select
'',--concat('003',a.tienda collate Modern_Spanish_CI_AS ,replace(cast(GETDATE() as date),'-',''),substring(replace(cast(getdate() as time(7)),':',''),1,6)),
a.Fecha,
a.BodegaD365,
a.TiendaD365,
0,
'',
a.Tipo,
0
from #Tabla a
where a.BodegaD365 = 'CENDIS' and a.Cantidad > 0 and a.Tipo = @Tipo
group by a.Fecha,a.BodegaD365,a.TiendaD365,a.tienda,a.Tipo

insert into @Encabezado
select
'',--concat('003',a.tienda collate Modern_Spanish_CI_AS,replace(cast(GETDATE() as date),'-',''),substring(replace(cast(getdate() as time(7)),':',''),1,6)),
a.Fecha,
a.BodegaD365,
a.TiendaD365,
0,
'',
a.Tipo,
0
from #Tabla a
where a.BodegaD365 = 'OTRINV' and a.Cantidad > 0 and a.Tipo = @Tipo
group by a.Fecha,a.BodegaD365,a.TiendaD365,a.tienda,a.Tipo

declare @Articulos as table
(
Itemid nvarchar(20),
ItemName nvarchar(60),
ItemGroup nvarchar (10),
SalesUnit nvarchar(10)
)

insert into @Articulos
select a.itemnumber, a.ProductName, a.ItemGroupId, a.SalesUnitSymbol
from /*[AZURED365].[D365Retail].*/[dbo].[ISSRetailProducts] a

declare
@id int,
@IdUnico nvarchar(30)

while exists (select * from @Encabezado where Estado = 0)
Begin

	truncate table #Detalle

	select	@id = a.id,
			@IdUnico =  replace(replace((concat('03',replace(a.tolocationID,'GT0','') ,FORMAT(getdate(),'yyMMdd'),substring(replace(cast(getdate() as time(7)),':',''),1,9))),' ',''),'.','')
	from @Encabezado a where a.Estado = 0 order by id desc

	--Select @id, @IdUnico

	update @Encabezado set TransferId = @IdUnico where id = @id

	insert into #Detalle (TransferId,[ShipDate],[ItemId],[StyleId],[ColorId],[SizeId],[ItemName],[ItemGroup],[QtySales],[UnitIdSales])
	select
		   @IdUnico --a.TransferId
		  ,a.ShipDate --[ShipDate]
		  ,b.[ItemId]
		  ,'' --[StyleId]
		  ,'' --[ColorId]
		  ,'' --[SizeId]
		  ,c.ItemName --[ItemName]
		  ,c.Itemgroup   --[ItemGroup]
		  ,b.[Cantidad] --
		  ,c.SalesUnit -- [UnitIdSales]
	from @Encabezado a
		inner join #Tabla b on b.tiendad365 collate Modern_Spanish_CI_AS = a.ToLocationId and b.fecha = a.ShipDate and B.bodegaD365 collate Modern_Spanish_CI_AS = a.FromLocationId
		inner join @Articulos c on c.Itemid collate SQL_Latin1_General_CP1_CI_AS = b.ItemId
	where a.id = @id

	update @Encabezado set Estado = 1 where id = @id

	insert into /*[AZURED365].[D365Retail].*/[dbo].[InventTransferOrder]
	select a.TransferId,a.ShipDate,a.FromLocationId,a.ToLocationId,a.TransferStatus,a.RelatedTransferId,a.[Description]
	from @Encabezado a where a.id = @id

	insert into /*[AZURED365].[D365Retail].*/[dbo].[InventTransferLIne]
	select * from #Detalle

end

update a
set a.ESTATUS = 1
from IFC_Distribuciones_v2 a
	inner join #Tabla b on b.Fecha = a.FECHA and  b.Tienda = a.CODIGO_TIENDA and b.ItemId = a.CODIGO_ART and b.Cantidad = a.CANTIDAD and b.Tipo = a.TIPO

drop table #Detalle
drop table #tabla

--delete IFC_Distribuciones

select 'Proceso exitoso.' R

/*
select distinct(tipo), count(*) from
--update
IFC_Distribuciones_v2
--set ESTATUS = 0
where ESTATUS = 0 --TIPO ='restaurante'
group by TIPO

select* from
--update
IFC_Distribuciones_v2
--set ESTATUS = 0
where ESTATUS = 1 --and TIPO ='Galletas'
--group by TIPO

select * from IFC_Distribuciones_v2 where tipo = 'Galletas' and ESTATUS = 0
*/
GO

IF @@TRANCOUNT = 0
BEGIN
    PRINT N'ERROR: la transacción se revirtió. No se ejecuta nada más; revisar el mensaje anterior.';
    SET NOEXEC ON;
END;
GO

--exec [IFC_Pr_MuestraDetalleDistribucione_v3] '20729','1'
CREATE OR ALTER Procedure [dbo].[IFC_Pr_MuestraDetalleDistribucione_v3]
(
	@Usuario int = 0,
	@Estatus int = -1
)
as

if @usuario = 0 and @Estatus = -1
begin
	select
	a.*,
	CONVERT(VARCHAR(10), FECHA, 103) FECHAMISTICA,
	b.PRODUCTNAME NOMBREPRODUCTO,
	c.[NAME] NOMBRETIENDA,
	c.storenumber TIENDAD365
	from [dbo].[IFC_Distribuciones_v2] a
		inner join ISSRetailProducts b on a.CODIGO_ART = b.ITEMNUMBER
		inner join ISSRetailStores c on c.ISSRETSTOREID = a.CODIGO_TIENDA
	where FECHA between DATEADD(day,-10,getDATE()) and (select max(FECHA) from IFC_Distribuciones_v2)
	order by 6 asc,3 asc,4 asc,2 asc
end
else
begin
	if @Usuario != 0 and @Estatus = -1
	begin
		select
		a.*,
		CONVERT(VARCHAR(10), FECHA, 103) FECHAMISTICA,
		b.PRODUCTNAME NOMBREPRODUCTO,
		c.[NAME] NOMBRETIENDA,
		c.storenumber TIENDAD365
		from [dbo].[IFC_Distribuciones_v2] a
			inner join ISSRetailProducts b on a.CODIGO_ART = b.ITEMNUMBER
			inner join ISSRetailStores c on c.ISSRETSTOREID = a.CODIGO_TIENDA
		where FECHA between DATEADD(day,-10,getDATE()) and (select max(FECHA) from IFC_Distribuciones_v2) and (USR_CREA = @Usuario or USR_UPDATE = @Usuario)
		order by 6 asc,3 asc,4 asc,2 asc
	end
	else
	begin
		if @Estatus != -1 and @Usuario = 0
		begin
			select
			a.*,
			CONVERT(VARCHAR(10), FECHA, 103) FECHAMISTICA,
			b.PRODUCTNAME NOMBREPRODUCTO,
			c.[NAME] NOMBRETIENDA,
			c.storenumber TIENDAD365
			from [dbo].[IFC_Distribuciones_v2] a
				inner join ISSRetailProducts b on a.CODIGO_ART = b.ITEMNUMBER
				inner join ISSRetailStores c on c.ISSRETSTOREID = a.CODIGO_TIENDA
			where FECHA between DATEADD(day,-10,getDATE()) and (select max(FECHA) from IFC_Distribuciones_v2) and ESTATUS = @Estatus
			order by 6 asc,3 asc,4 asc,2 asc
		end
		else
		begin
			if @Estatus != -1 and @Usuario != 0
			begin
				select
				a.*,
				CONVERT(VARCHAR(10), FECHA, 103) FECHAMISTICA,
				b.PRODUCTNAME NOMBREPRODUCTO,
				c.[NAME] NOMBRETIENDA,
				c.storenumber TIENDAD365
				from [dbo].[IFC_Distribuciones_v2] a
					inner join ISSRetailProducts b on a.CODIGO_ART = b.ITEMNUMBER
					inner join ISSRetailStores c on c.ISSRETSTOREID = a.CODIGO_TIENDA
				where FECHA between DATEADD(day,-10,getDATE()) and (select max(FECHA) from IFC_Distribuciones_v2) and ESTATUS = @Estatus and (USR_CREA = @Usuario or USR_UPDATE = @Usuario)
				order by 6 asc,3 asc,4 asc,2 asc
			end
		end
	end
end
GO

SET NOEXEC OFF;
GO

-- ─── CONTROL ─────────────────────────────────────────────────────────────────────────
-- Esperado: los 2 SP con fecha_modificacion de hoy; transaccion_abierta = 1.
SELECT name AS sp, modify_date AS fecha_modificacion
FROM sys.procedures
WHERE name IN (N'IFC_Pr_InsertaProyYDistribucion_v2', N'IFC_Pr_MuestraDetalleDistribucione_v3');

SELECT @@TRANCOUNT AS transaccion_abierta;

-- Si salen los 2 SP y la transacción sigue abierta, en ESTA MISMA ventana:
-- COMMIT TRANSACTION;
-- (o ROLLBACK TRANSACTION; si falta alguno o hubo error)
