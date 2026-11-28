/*
HospitalDB - mejoras de integridad y operacion, 26 de noviembre de 2026.
SQL Server 2016 SP1 o posterior. Ejecutar completo en SSMS/Azure Data Studio
con una misma conexion y una cuenta autorizada para modificar el esquema.

USO:
- Si HospitalDB no existe, crea la base y sus 112 tablas.
- Si conserva el esquema original, aplica las mejoras sobre los datos existentes.
- La seccion de mejoras es transaccional: un dato incompatible revierte esa
  seccion y muestra el motivo. Corregir los datos y ejecutar nuevamente.
- No se borra/recrea la base ni se descartan datos para resolver problemas.
- Se puede ejecutar nuevamente. No usar con un esquema ajeno al original.

DECISION EXPRESA DEL USUARIO:
NO se agregan UNIQUE ni indices unicos, ni se modifica el control de duplicados
de las relaciones restantes. usuarios_roles se sustituye por usuarios.rol_id;
sus asignaciones anteriores se conservan en la bitacora antes de retirar la tabla.
Se conservan las tres restricciones UNIQUE originales. Las dos columnas/tablas
de cedulas permanecen intactas por pertenecer al tema pendiente de duplicacion.
Las reglas de disponibilidad impiden empalmes de citas/camas; no sustituyen
las restricciones de duplicados pendientes para tablas de relaciones.

CAMBIOS DE INTERFAZ QUE DEBE CONOCER LA APLICACION:
- Cada usuario tiene como maximo un rol mediante usuarios.rol_id (FK a roles).
  NULL representa una cuenta aun sin rol asignado. roles_permisos se conserva.
  Si la tabla anterior contiene varios roles activos distintos para un usuario,
  la migracion se revierte y solicita resolver esa asignacion: no elige uno.
  Todas las filas anteriores, incluidas inactivas y repetidas, se archivan en
  bitacora_auditoria como DELETE, con el motivo del cambio y su contenido JSON.
- subtotal de detalles/cargos, neto_pagar y total de facturas son calculados:
  omitirlos en INSERT/UPDATE. Se redondean a dos decimales.
- total de compras, subtotal de facturas y saldo_actual se mantienen solos.
- cantidad_disponible se acepta al crear un inventario como saldo inicial;
  despues solo cambia mediante movimientos (incluida su baja/reactivacion).
- Un traspaso requiere dos movimientos opuestos en una sola transaccion.
  Compras y devoluciones NO mueven existencias por si mismas: registrar el
  movimiento en el inventario/almacen concreto dentro de la misma transaccion.
- No cambiar afecta_signo de un tipo de movimiento ya utilizado.
- detalle_ordenes_medicas sustituye referencia_id/referencia_tipo por:
  estudio_lab_id, estudio_img_id, receta_id, procedimiento_id (FK reales).
  Admite cero referencias para un detalle descriptivo o pendiente, o una sola.
- citas.duracion_minutos: NULL toma la duracion del tipo al guardar la cita;
  luego queda fijada. fecha_hora_fin es calculada. Intervalos [inicio, fin).
- estatus_citas.bloquea_agenda controla si una cita reserva doctor/consultorio;
  cancelada/cancelado se inicializan en 0, los otros estados en 1.
- hospitalizaciones con fecha_egreso NULL mantienen la cama ocupada.
  Cerrar la hospitalizacion libera la cama; mantenimiento no admite ingresos.
- Las relaciones se verifican tambien cuando se modifica su registro padre.
- Las operaciones concurrentes usan bloqueos transaccionales. La aplicacion
  debe reintentar la transaccion completa ante un interbloqueo (error 1205).
- Auditoria: configurar el usuario de la aplicacion en cada conexion con:
    EXEC sys.sp_set_session_context @key=N'usuario_id', @value=123;
  Sin contexto se registra usuario NULL y el login real de SQL Server.
  Para limpiar al devolver una conexion al pool, usar @value=NULL.
  El contexto lo establece la capa autenticada, no texto enviado por el cliente.
  Se guarda antes/despues en JSON; contrasena_hash queda excluida del contenido.
  La bitacora no permite UPDATE/DELETE ordinarios y no se audita a si misma.
- No deshabilitar desencadenadores ni restricciones para las operaciones normales.

SALDO DE CUENTA:
  cargos activos + detalles de facturas activas no vinculados a cargo
  + impuestos de facturas activas - pagos activos.
  Se excluyen facturas canceladas. No se permite cancelar/desactivar una factura
  que conserve pagos activos: registrar previamente la reversion correspondiente.
  El saldo puede ser negativo (saldo a favor). Moneda/tasas no se infieren.

REFERENCIAS TECNICAS (Microsoft Learn):
https://learn.microsoft.com/sql/t-sql/statements/create-trigger-transact-sql
https://learn.microsoft.com/sql/t-sql/functions/trigger-nestlevel-transact-sql
https://learn.microsoft.com/sql/relational-databases/tables/primary-and-foreign-key-constraints
*/

/* ============================================================================
   BASE DE DATOS: HospitalDB
   Proyecto escolar - Red de hospitales privados (multi-hospital)
   Motor: SQL Server (T-SQL)

   Convenciones:
   - Toda tabla tiene PK <tabla>_id INT IDENTITY(1,1).
   - Toda tabla tiene columnas de auditoria: fecha_creacion, fecha_modificacion,
     creado_por, modificado_por (ambas FK a usuarios) y activo (BIT, borrado logico).
   - No se usan ON DELETE CASCADE para evitar rutas de cascada multiples/ciclicas
     (SQL Server las rechaza en un grafo tan interconectado). Los borrados se
     hacen logicos vía la columna "activo".
   - Las tablas se crean en orden de dependencia. La tabla "usuarios" se crea
     primero (bootstrap) y su FK hacia "empleados" se agrega al final con ALTER.
   ============================================================================ */

IF DB_ID('HospitalDB') IS NULL
BEGIN
    CREATE DATABASE HospitalDB;
END
GO

USE HospitalDB;
GO

/* ============================================================================
   MODULO 0: BOOTSTRAP DE SEGURIDAD (usuarios primero, todo lo demas depende de el)
   ============================================================================ */

IF OBJECT_ID(N'dbo.usuarios', N'U') IS NULL
BEGIN
CREATE TABLE dbo.usuarios (
    usuario_id INT IDENTITY(1,1) PRIMARY KEY,
    rol_id INT NULL, -- FK a roles agregada en la migracion
    empleado_id INT NULL, -- FK a empleados se agrega mas abajo (ALTER), evita dependencia circular
    nombre_usuario VARCHAR(50) NOT NULL UNIQUE,
    contrasena_hash VARCHAR(256) NOT NULL,
    correo VARCHAR(150) NULL,
    ultimo_acceso DATETIME2 NULL,
    requiere_cambio_password BIT NOT NULL DEFAULT 1,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.roles', N'U') IS NULL
BEGIN
CREATE TABLE dbo.roles (
    rol_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_rol NVARCHAR(50) NOT NULL,
    descripcion NVARCHAR(200) NULL,
    nivel_acceso INT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.permisos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.permisos (
    permiso_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_permiso NVARCHAR(100) NOT NULL,
    modulo NVARCHAR(80) NULL,
    descripcion NVARCHAR(200) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.roles_permisos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.roles_permisos (
    roles_permisos_id INT IDENTITY(1,1) PRIMARY KEY,
    rol_id INT NOT NULL REFERENCES roles(rol_id),
    permiso_id INT NOT NULL REFERENCES permisos(permiso_id),
    fecha_asignacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

-- Un solo rol por usuario: se utiliza usuarios.rol_id.
GO

IF OBJECT_ID(N'dbo.bitacora_auditoria', N'U') IS NULL
BEGIN
CREATE TABLE dbo.bitacora_auditoria (
    bitacora_id INT IDENTITY(1,1) PRIMARY KEY,
    usuario_id INT NULL REFERENCES usuarios(usuario_id),
    tabla_afectada VARCHAR(100) NOT NULL,
    registro_id INT NOT NULL,
    accion VARCHAR(20) NOT NULL, -- INSERT / UPDATE / DELETE
    fecha_accion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    detalle NVARCHAR(MAX) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 1: CATALOGOS GENERALES
   ============================================================================ */

IF OBJECT_ID(N'dbo.paises', N'U') IS NULL
BEGIN
CREATE TABLE dbo.paises (
    pais_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_pais NVARCHAR(100) NOT NULL,
    nacionalidad NVARCHAR(80) NULL,
    codigo_iso VARCHAR(3) NULL,
    codigo_telefono VARCHAR(5) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.estados', N'U') IS NULL
BEGIN
CREATE TABLE dbo.estados (
    estado_id INT IDENTITY(1,1) PRIMARY KEY,
    pais_id INT NOT NULL REFERENCES paises(pais_id),
    nombre_estado NVARCHAR(100) NOT NULL,
    codigo_estado VARCHAR(10) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.ciudades', N'U') IS NULL
BEGIN
CREATE TABLE dbo.ciudades (
    ciudad_id INT IDENTITY(1,1) PRIMARY KEY,
    estado_id INT NOT NULL REFERENCES estados(estado_id),
    nombre_ciudad NVARCHAR(100) NOT NULL,
    codigo_ciudad VARCHAR(10) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.codigos_postales', N'U') IS NULL
BEGIN
CREATE TABLE dbo.codigos_postales (
    codigo_postal_id INT IDENTITY(1,1) PRIMARY KEY,
    ciudad_id INT NOT NULL REFERENCES ciudades(ciudad_id),
    codigo VARCHAR(10) NOT NULL,
    colonia NVARCHAR(100) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.tipos_sangre', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_sangre (
    tipo_sangre_id INT IDENTITY(1,1) PRIMARY KEY,
    tipo VARCHAR(5) NOT NULL,
    descripcion NVARCHAR(200) NULL,
    es_donante_universal BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.generos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.generos (
    genero_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_genero NVARCHAR(30) NOT NULL,
    abreviatura VARCHAR(5) NULL,
    descripcion NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.estados_civiles', N'U') IS NULL
BEGIN
CREATE TABLE dbo.estados_civiles (
    estado_civil_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(30) NOT NULL,
    abreviatura VARCHAR(5) NULL,
    descripcion NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.ocupaciones', N'U') IS NULL
BEGIN
CREATE TABLE dbo.ocupaciones (
    ocupacion_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    sector NVARCHAR(80) NULL,
    descripcion NVARCHAR(200) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.monedas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.monedas (
    moneda_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(50) NOT NULL,
    codigo_iso VARCHAR(3) NOT NULL,
    simbolo VARCHAR(5) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.unidades_medida', N'U') IS NULL
BEGIN
CREATE TABLE dbo.unidades_medida (
    unidad_medida_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(50) NOT NULL,
    abreviatura VARCHAR(10) NULL,
    tipo_unidad VARCHAR(30) NULL, -- peso, volumen, unidad
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.tipos_movimiento_inventario', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_movimiento_inventario (
    tipo_movimiento_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(50) NOT NULL, -- entrada, salida, traspaso, ajuste, merma
    afecta_signo SMALLINT NOT NULL, -- +1 suma al inventario, -1 resta
    descripcion NVARCHAR(200) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 2: ORGANIZACION HOSPITALARIA / INFRAESTRUCTURA
   ============================================================================ */

IF OBJECT_ID(N'dbo.hospitales', N'U') IS NULL
BEGIN
CREATE TABLE dbo.hospitales (
    hospital_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_hospital NVARCHAR(150) NOT NULL,
    rfc VARCHAR(20) NULL,
    direccion NVARCHAR(250) NULL,
    ciudad_id INT NULL REFERENCES ciudades(ciudad_id),
    codigo_postal_id INT NULL REFERENCES codigos_postales(codigo_postal_id),
    telefono VARCHAR(20) NULL,
    correo VARCHAR(150) NULL,
    fecha_apertura DATE NULL,
    nivel_atencion VARCHAR(30) NULL, -- 1er / 2do / 3er nivel
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.edificios', N'U') IS NULL
BEGIN
CREATE TABLE dbo.edificios (
    edificio_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    nombre_edificio NVARCHAR(100) NOT NULL,
    num_pisos INT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.pisos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.pisos (
    piso_id INT IDENTITY(1,1) PRIMARY KEY,
    edificio_id INT NOT NULL REFERENCES edificios(edificio_id),
    numero_piso INT NOT NULL,
    nombre NVARCHAR(80) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.areas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.areas (
    area_id INT IDENTITY(1,1) PRIMARY KEY,
    piso_id INT NOT NULL REFERENCES pisos(piso_id),
    nombre_area NVARCHAR(100) NOT NULL,
    tipo_area VARCHAR(50) NULL, -- urgencias, hospitalizacion, consulta externa, etc.
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.consultorios', N'U') IS NULL
BEGIN
CREATE TABLE dbo.consultorios (
    consultorio_id INT IDENTITY(1,1) PRIMARY KEY,
    area_id INT NOT NULL REFERENCES areas(area_id),
    numero_consultorio VARCHAR(20) NOT NULL,
    capacidad INT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.quirofanos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.quirofanos (
    quirofano_id INT IDENTITY(1,1) PRIMARY KEY,
    area_id INT NOT NULL REFERENCES areas(area_id),
    numero_quirofano VARCHAR(20) NOT NULL,
    tipo_quirofano VARCHAR(50) NULL,
    equipado_para NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.habitaciones', N'U') IS NULL
BEGIN
CREATE TABLE dbo.habitaciones (
    habitacion_id INT IDENTITY(1,1) PRIMARY KEY,
    area_id INT NOT NULL REFERENCES areas(area_id),
    numero_habitacion VARCHAR(20) NOT NULL,
    tipo_habitacion VARCHAR(30) NULL, -- individual, compartida, UCI
    capacidad_camas INT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.camas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.camas (
    cama_id INT IDENTITY(1,1) PRIMARY KEY,
    habitacion_id INT NOT NULL REFERENCES habitaciones(habitacion_id),
    numero_cama VARCHAR(10) NOT NULL,
    estatus_cama VARCHAR(20) NOT NULL DEFAULT 'disponible', -- disponible, ocupada, mantenimiento
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.almacenes', N'U') IS NULL
BEGIN
CREATE TABLE dbo.almacenes (
    almacen_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    nombre_almacen NVARCHAR(100) NOT NULL,
    tipo_almacen VARCHAR(30) NOT NULL, -- farmacia, insumos, general
    ubicacion NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 3: PERSONAL / RECURSOS HUMANOS
   ============================================================================ */

IF OBJECT_ID(N'dbo.departamentos_rh', N'U') IS NULL
BEGIN
CREATE TABLE dbo.departamentos_rh (
    departamento_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    nombre_departamento NVARCHAR(100) NOT NULL,
    descripcion NVARCHAR(200) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.puestos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.puestos (
    puesto_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_puesto NVARCHAR(100) NOT NULL,
    nivel_jerarquico INT NULL,
    descripcion NVARCHAR(200) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.tipos_contrato', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_contrato (
    tipo_contrato_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(50) NOT NULL,
    descripcion NVARCHAR(200) NULL,
    duracion_meses INT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.empleados', N'U') IS NULL
BEGIN
CREATE TABLE dbo.empleados (
    empleado_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    departamento_id INT NULL REFERENCES departamentos_rh(departamento_id),
    puesto_id INT NULL REFERENCES puestos(puesto_id),
    nombre VARCHAR(100) NOT NULL,
    apellido_paterno VARCHAR(100) NOT NULL,
    apellido_materno VARCHAR(100) NULL,
    fecha_nacimiento DATE NULL,
    genero_id INT NULL REFERENCES generos(genero_id),
    curp VARCHAR(18) NULL,
    rfc VARCHAR(13) NULL,
    telefono VARCHAR(20) NULL,
    correo VARCHAR(150) NULL,
    direccion NVARCHAR(250) NULL,
    fecha_ingreso DATE NULL,
    tipo_identificacion NVARCHAR(50) NULL,
    numero_identificacion VARCHAR(50) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

-- Cierra la dependencia circular usuarios <-> empleados
IF NOT EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name=N'FK_usuarios_empleado' AND parent_object_id=OBJECT_ID(N'dbo.usuarios'))
ALTER TABLE dbo.usuarios ADD CONSTRAINT FK_usuarios_empleado FOREIGN KEY (empleado_id) REFERENCES dbo.empleados(empleado_id);
GO

IF OBJECT_ID(N'dbo.especialidades_medicas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.especialidades_medicas (
    especialidad_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_especialidad NVARCHAR(100) NOT NULL,
    descripcion NVARCHAR(300) NULL,
    requiere_subespecialidad BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.doctores', N'U') IS NULL
BEGIN
CREATE TABLE dbo.doctores (
    doctor_id INT IDENTITY(1,1) PRIMARY KEY,
    empleado_id INT NOT NULL UNIQUE REFERENCES empleados(empleado_id),
    cedula_profesional VARCHAR(30) NULL,
    universidad NVARCHAR(150) NULL,
    anos_experiencia INT NULL,
    biografia NVARCHAR(MAX) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.doctores_especialidades', N'U') IS NULL
BEGIN
CREATE TABLE dbo.doctores_especialidades (
    doctores_especialidades_id INT IDENTITY(1,1) PRIMARY KEY,
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    especialidad_id INT NOT NULL REFERENCES especialidades_medicas(especialidad_id),
    es_principal BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.cedulas_profesionales', N'U') IS NULL
BEGIN
CREATE TABLE dbo.cedulas_profesionales (
    cedula_id INT IDENTITY(1,1) PRIMARY KEY,
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    numero_cedula VARCHAR(30) NOT NULL,
    tipo_cedula VARCHAR(30) NULL, -- licenciatura, especialidad, subespecialidad
    fecha_expedicion DATE NULL,
    institucion_emisora NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.turnos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.turnos (
    turno_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    nombre_turno NVARCHAR(50) NOT NULL,
    hora_inicio TIME NOT NULL,
    hora_fin TIME NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.horarios_empleados', N'U') IS NULL
BEGIN
CREATE TABLE dbo.horarios_empleados (
    horario_id INT IDENTITY(1,1) PRIMARY KEY,
    empleado_id INT NOT NULL REFERENCES empleados(empleado_id),
    turno_id INT NOT NULL REFERENCES turnos(turno_id),
    dia_semana VARCHAR(15) NOT NULL,
    hora_entrada TIME NULL,
    hora_salida TIME NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.contratos_laborales', N'U') IS NULL
BEGIN
CREATE TABLE dbo.contratos_laborales (
    contrato_id INT IDENTITY(1,1) PRIMARY KEY,
    empleado_id INT NOT NULL REFERENCES empleados(empleado_id),
    tipo_contrato_id INT NOT NULL REFERENCES tipos_contrato(tipo_contrato_id),
    fecha_inicio DATE NOT NULL,
    fecha_fin DATE NULL,
    salario_base DECIMAL(12,2) NOT NULL,
    moneda_id INT NULL REFERENCES monedas(moneda_id),
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.nominas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.nominas (
    nomina_id INT IDENTITY(1,1) PRIMARY KEY,
    empleado_id INT NOT NULL REFERENCES empleados(empleado_id),
    periodo_inicio DATE NOT NULL,
    periodo_fin DATE NOT NULL,
    percepciones DECIMAL(12,2) NOT NULL DEFAULT 0,
    deducciones DECIMAL(12,2) NOT NULL DEFAULT 0,
    neto_pagar DECIMAL(12,2) NOT NULL DEFAULT 0,
    fecha_pago DATE NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.asistencias', N'U') IS NULL
BEGIN
CREATE TABLE dbo.asistencias (
    asistencia_id INT IDENTITY(1,1) PRIMARY KEY,
    empleado_id INT NOT NULL REFERENCES empleados(empleado_id),
    fecha DATE NOT NULL,
    hora_entrada TIME NULL,
    hora_salida TIME NULL,
    estatus VARCHAR(20) NOT NULL DEFAULT 'presente', -- presente, falta, retardo
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.vacaciones_permisos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.vacaciones_permisos (
    permiso_id INT IDENTITY(1,1) PRIMARY KEY,
    empleado_id INT NOT NULL REFERENCES empleados(empleado_id),
    tipo VARCHAR(30) NOT NULL, -- vacaciones, permiso, incapacidad
    fecha_inicio DATE NOT NULL,
    fecha_fin DATE NOT NULL,
    motivo NVARCHAR(250) NULL,
    estatus VARCHAR(20) NOT NULL DEFAULT 'pendiente',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.capacitaciones', N'U') IS NULL
BEGIN
CREATE TABLE dbo.capacitaciones (
    capacitacion_id INT IDENTITY(1,1) PRIMARY KEY,
    empleado_id INT NOT NULL REFERENCES empleados(empleado_id),
    nombre_curso NVARCHAR(150) NOT NULL,
    institucion NVARCHAR(150) NULL,
    fecha_inicio DATE NULL,
    fecha_fin DATE NULL,
    horas_duracion INT NULL,
    certificado BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 4: PACIENTES
   ============================================================================ */

IF OBJECT_ID(N'dbo.pacientes', N'U') IS NULL
BEGIN
CREATE TABLE dbo.pacientes (
    paciente_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre VARCHAR(100) NOT NULL,
    apellido_paterno VARCHAR(100) NOT NULL,
    apellido_materno VARCHAR(100) NULL,
    fecha_nacimiento DATE NOT NULL,
    genero_id INT NULL REFERENCES generos(genero_id),
    tipo_sangre_id INT NULL REFERENCES tipos_sangre(tipo_sangre_id),
    estado_civil_id INT NULL REFERENCES estados_civiles(estado_civil_id),
    curp VARCHAR(18) NULL,
    rfc VARCHAR(13) NULL,
    telefono VARCHAR(20) NULL,
    correo VARCHAR(150) NULL,
    direccion NVARCHAR(250) NULL,
    ciudad_id INT NULL REFERENCES ciudades(ciudad_id),
    tipo_identificacion NVARCHAR(50) NULL,
    numero_identificacion VARCHAR(50) NULL,
    pais_nacionalidad_id INT NULL REFERENCES paises(pais_id),
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.contactos_emergencia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.contactos_emergencia (
    contacto_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    nombre_contacto VARCHAR(150) NOT NULL,
    parentesco NVARCHAR(50) NULL,
    telefono VARCHAR(20) NOT NULL,
    correo VARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.alergias', N'U') IS NULL
BEGIN
CREATE TABLE dbo.alergias (
    alergia_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_alergia NVARCHAR(100) NOT NULL,
    tipo_alergia VARCHAR(30) NULL, -- medicamento, alimento, ambiental
    descripcion NVARCHAR(250) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.pacientes_alergias', N'U') IS NULL
BEGIN
CREATE TABLE dbo.pacientes_alergias (
    pacientes_alergias_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    alergia_id INT NOT NULL REFERENCES alergias(alergia_id),
    severidad VARCHAR(20) NULL,
    fecha_diagnostico DATE NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.antecedentes_medicos_familiares', N'U') IS NULL
BEGIN
CREATE TABLE dbo.antecedentes_medicos_familiares (
    antecedente_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    parentesco NVARCHAR(50) NULL,
    enfermedad NVARCHAR(150) NOT NULL,
    observaciones NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.aseguradoras', N'U') IS NULL
BEGIN
CREATE TABLE dbo.aseguradoras (
    aseguradora_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_aseguradora NVARCHAR(150) NOT NULL,
    telefono VARCHAR(20) NULL,
    correo VARCHAR(150) NULL,
    sitio_web NVARCHAR(200) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.polizas_seguro', N'U') IS NULL
BEGIN
CREATE TABLE dbo.polizas_seguro (
    poliza_id INT IDENTITY(1,1) PRIMARY KEY,
    aseguradora_id INT NOT NULL REFERENCES aseguradoras(aseguradora_id),
    numero_poliza VARCHAR(50) NOT NULL,
    tipo_cobertura NVARCHAR(150) NULL,
    fecha_inicio DATE NOT NULL,
    fecha_vencimiento DATE NULL,
    monto_cobertura DECIMAL(12,2) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.pacientes_seguros', N'U') IS NULL
BEGIN
CREATE TABLE dbo.pacientes_seguros (
    pacientes_seguros_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    poliza_id INT NOT NULL REFERENCES polizas_seguro(poliza_id),
    es_titular BIT NOT NULL DEFAULT 1,
    parentesco NVARCHAR(50) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.discapacidades', N'U') IS NULL
BEGIN
CREATE TABLE dbo.discapacidades (
    discapacidad_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    descripcion NVARCHAR(250) NULL,
    tipo_discapacidad VARCHAR(50) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.pacientes_discapacidades', N'U') IS NULL
BEGIN
CREATE TABLE dbo.pacientes_discapacidades (
    pacientes_discapacidades_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    discapacidad_id INT NOT NULL REFERENCES discapacidades(discapacidad_id),
    grado VARCHAR(20) NULL,
    observaciones NVARCHAR(250) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.tutores_responsables', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tutores_responsables (
    tutor_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    nombre VARCHAR(150) NOT NULL,
    parentesco NVARCHAR(50) NULL,
    telefono VARCHAR(20) NULL,
    numero_identificacion VARCHAR(50) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 5: CITAS Y CONSULTAS
   ============================================================================ */

IF OBJECT_ID(N'dbo.tipos_cita', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_cita (
    tipo_cita_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(50) NOT NULL,
    duracion_minutos INT NOT NULL DEFAULT 30,
    requiere_confirmacion BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.estatus_citas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.estatus_citas (
    estatus_cita_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(30) NOT NULL, -- programada, confirmada, cancelada, atendida
    descripcion NVARCHAR(150) NULL,
    color_hex VARCHAR(7) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.citas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.citas (
    cita_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    consultorio_id INT NULL REFERENCES consultorios(consultorio_id),
    tipo_cita_id INT NOT NULL REFERENCES tipos_cita(tipo_cita_id),
    estatus_cita_id INT NOT NULL REFERENCES estatus_citas(estatus_cita_id),
    fecha_hora DATETIME2 NOT NULL,
    motivo NVARCHAR(250) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.motivos_consulta', N'U') IS NULL
BEGIN
CREATE TABLE dbo.motivos_consulta (
    motivo_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(150) NOT NULL,
    categoria VARCHAR(50) NULL,
    descripcion NVARCHAR(200) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.catalogo_cie10', N'U') IS NULL
BEGIN
CREATE TABLE dbo.catalogo_cie10 (
    cie10_id INT IDENTITY(1,1) PRIMARY KEY,
    codigo VARCHAR(10) NOT NULL UNIQUE,
    descripcion NVARCHAR(300) NOT NULL,
    categoria NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.consultas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.consultas (
    consulta_id INT IDENTITY(1,1) PRIMARY KEY,
    cita_id INT NULL REFERENCES citas(cita_id),
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    consultorio_id INT NULL REFERENCES consultorios(consultorio_id),
    motivo_id INT NULL REFERENCES motivos_consulta(motivo_id),
    fecha_hora DATETIME2 NOT NULL,
    resumen NVARCHAR(MAX) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.diagnosticos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.diagnosticos (
    diagnostico_id INT IDENTITY(1,1) PRIMARY KEY,
    consulta_id INT NOT NULL REFERENCES consultas(consulta_id),
    cie10_id INT NOT NULL REFERENCES catalogo_cie10(cie10_id),
    tipo_diagnostico VARCHAR(20) NULL, -- presuntivo, definitivo
    observaciones NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.signos_vitales', N'U') IS NULL
BEGIN
CREATE TABLE dbo.signos_vitales (
    signo_id INT IDENTITY(1,1) PRIMARY KEY,
    consulta_id INT NOT NULL REFERENCES consultas(consulta_id),
    temperatura DECIMAL(4,1) NULL,
    presion_arterial VARCHAR(10) NULL,
    frecuencia_cardiaca INT NULL,
    frecuencia_respiratoria INT NULL,
    saturacion_oxigeno DECIMAL(5,2) NULL,
    peso DECIMAL(5,2) NULL,
    talla DECIMAL(5,2) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.notas_medicas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.notas_medicas (
    nota_id INT IDENTITY(1,1) PRIMARY KEY,
    consulta_id INT NULL REFERENCES consultas(consulta_id),
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    fecha_hora DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    tipo_nota VARCHAR(30) NULL,
    contenido NVARCHAR(MAX) NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 6: EXPEDIENTE CLINICO / HOSPITALIZACION / CIRUGIA
   ============================================================================ */

IF OBJECT_ID(N'dbo.expedientes_clinicos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.expedientes_clinicos (
    expediente_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    numero_expediente VARCHAR(30) NOT NULL,
    fecha_apertura DATE NOT NULL,
    observaciones_generales NVARCHAR(MAX) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.admisiones', N'U') IS NULL
BEGIN
CREATE TABLE dbo.admisiones (
    admision_id INT IDENTITY(1,1) PRIMARY KEY,
    expediente_id INT NOT NULL REFERENCES expedientes_clinicos(expediente_id),
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    tipo_admision VARCHAR(30) NOT NULL, -- urgencia, programada, traslado
    fecha_admision DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    motivo NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.tipos_alta', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_alta (
    tipo_alta_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(50) NOT NULL, -- mejoria, voluntaria, defuncion, traslado
    descripcion NVARCHAR(200) NULL,
    requiere_seguimiento BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.altas_medicas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.altas_medicas (
    alta_id INT IDENTITY(1,1) PRIMARY KEY,
    admision_id INT NOT NULL REFERENCES admisiones(admision_id),
    tipo_alta_id INT NOT NULL REFERENCES tipos_alta(tipo_alta_id),
    fecha_alta DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    resumen_clinico NVARCHAR(MAX) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.hospitalizaciones', N'U') IS NULL
BEGIN
CREATE TABLE dbo.hospitalizaciones (
    hospitalizacion_id INT IDENTITY(1,1) PRIMARY KEY,
    admision_id INT NOT NULL REFERENCES admisiones(admision_id),
    cama_id INT NOT NULL REFERENCES camas(cama_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    fecha_ingreso DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_egreso DATETIME2 NULL,
    diagnostico_ingreso NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.tipos_cirugia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_cirugia (
    tipo_cirugia_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(150) NOT NULL,
    duracion_estimada_min INT NULL,
    riesgo VARCHAR(20) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.cirugias', N'U') IS NULL
BEGIN
CREATE TABLE dbo.cirugias (
    cirugia_id INT IDENTITY(1,1) PRIMARY KEY,
    hospitalizacion_id INT NULL REFERENCES hospitalizaciones(hospitalizacion_id),
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    quirofano_id INT NOT NULL REFERENCES quirofanos(quirofano_id),
    tipo_cirugia_id INT NOT NULL REFERENCES tipos_cirugia(tipo_cirugia_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id), -- cirujano principal
    fecha_hora_inicio DATETIME2 NOT NULL,
    fecha_hora_fin DATETIME2 NULL,
    resultado NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.procedimientos_medicos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.procedimientos_medicos (
    procedimiento_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    consulta_id INT NULL REFERENCES consultas(consulta_id),
    nombre_procedimiento NVARCHAR(150) NOT NULL,
    fecha_hora DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    observaciones NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.consentimientos_informados', N'U') IS NULL
BEGIN
CREATE TABLE dbo.consentimientos_informados (
    consentimiento_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    cirugia_id INT NULL REFERENCES cirugias(cirugia_id),
    procedimiento_id INT NULL REFERENCES procedimientos_medicos(procedimiento_id),
    tipo_consentimiento VARCHAR(50) NOT NULL,
    fecha_firma DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    firmado_por VARCHAR(150) NOT NULL,
    archivo_url NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.evolucion_pacientes', N'U') IS NULL
BEGIN
CREATE TABLE dbo.evolucion_pacientes (
    evolucion_id INT IDENTITY(1,1) PRIMARY KEY,
    hospitalizacion_id INT NOT NULL REFERENCES hospitalizaciones(hospitalizacion_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    fecha_hora DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    nota_evolucion NVARCHAR(MAX) NOT NULL,
    estado_paciente VARCHAR(30) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 7: LABORATORIO E IMAGENOLOGIA
   ============================================================================ */

IF OBJECT_ID(N'dbo.tipos_estudio_laboratorio', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_estudio_laboratorio (
    tipo_estudio_lab_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(150) NOT NULL,
    unidad_medida_id INT NULL REFERENCES unidades_medida(unidad_medida_id),
    valor_referencia NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.estudios_laboratorio', N'U') IS NULL
BEGIN
CREATE TABLE dbo.estudios_laboratorio (
    estudio_lab_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    tipo_estudio_lab_id INT NOT NULL REFERENCES tipos_estudio_laboratorio(tipo_estudio_lab_id),
    fecha_solicitud DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_toma_muestra DATETIME2 NULL,
    estatus VARCHAR(20) NOT NULL DEFAULT 'pendiente',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.resultados_laboratorio', N'U') IS NULL
BEGIN
CREATE TABLE dbo.resultados_laboratorio (
    resultado_lab_id INT IDENTITY(1,1) PRIMARY KEY,
    estudio_lab_id INT NOT NULL REFERENCES estudios_laboratorio(estudio_lab_id),
    valor_obtenido NVARCHAR(150) NOT NULL,
    unidad_medida_id INT NULL REFERENCES unidades_medida(unidad_medida_id),
    interpretacion VARCHAR(30) NULL, -- normal, anormal
    fecha_resultado DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    validado_por_doctor_id INT NULL REFERENCES doctores(doctor_id),
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.tipos_estudio_imagenologia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.tipos_estudio_imagenologia (
    tipo_estudio_img_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(150) NOT NULL,
    modalidad VARCHAR(50) NULL, -- rayos X, TAC, resonancia, ultrasonido
    requiere_contraste BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.estudios_imagenologia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.estudios_imagenologia (
    estudio_img_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    tipo_estudio_img_id INT NOT NULL REFERENCES tipos_estudio_imagenologia(tipo_estudio_img_id),
    fecha_solicitud DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_realizacion DATETIME2 NULL,
    estatus VARCHAR(20) NOT NULL DEFAULT 'pendiente',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.resultados_imagenologia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.resultados_imagenologia (
    resultado_img_id INT IDENTITY(1,1) PRIMARY KEY,
    estudio_img_id INT NOT NULL REFERENCES estudios_imagenologia(estudio_img_id),
    hallazgos NVARCHAR(MAX) NOT NULL,
    archivo_url NVARCHAR(300) NULL,
    radiologo_doctor_id INT NULL REFERENCES doctores(doctor_id),
    fecha_resultado DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.ordenes_medicas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.ordenes_medicas (
    orden_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    consulta_id INT NULL REFERENCES consultas(consulta_id),
    fecha_hora DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    tipo_orden VARCHAR(30) NOT NULL, -- laboratorio, imagen, medicamento, procedimiento
    estatus VARCHAR(20) NOT NULL DEFAULT 'pendiente',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.detalle_ordenes_medicas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.detalle_ordenes_medicas (
    detalle_orden_id INT IDENTITY(1,1) PRIMARY KEY,
    orden_id INT NOT NULL REFERENCES ordenes_medicas(orden_id),
    descripcion NVARCHAR(250) NOT NULL,
    cantidad INT NOT NULL DEFAULT 1,
    referencia_id INT NULL, -- id del estudio/receta relacionado segun tipo_orden (referencia polimorfica, sin FK)
    referencia_tipo VARCHAR(30) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 8: FARMACIA (catalogo, recetas, inventario detallado)
   ============================================================================ */

IF OBJECT_ID(N'dbo.categorias_medicamentos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.categorias_medicamentos (
    categoria_medicamento_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    descripcion NVARCHAR(250) NULL,
    requiere_refrigeracion BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.laboratorios_farmaceuticos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.laboratorios_farmaceuticos (
    laboratorio_farmaceutico_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(150) NOT NULL,
    pais_id INT NULL REFERENCES paises(pais_id),
    telefono VARCHAR(20) NULL,
    correo VARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.medicamentos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.medicamentos (
    medicamento_id INT IDENTITY(1,1) PRIMARY KEY,
    categoria_medicamento_id INT NULL REFERENCES categorias_medicamentos(categoria_medicamento_id),
    laboratorio_farmaceutico_id INT NULL REFERENCES laboratorios_farmaceuticos(laboratorio_farmaceutico_id),
    nombre_comercial NVARCHAR(150) NOT NULL,
    nombre_generico NVARCHAR(150) NOT NULL,
    via_administracion NVARCHAR(50) NULL,
    requiere_receta BIT NOT NULL DEFAULT 1,
    controlado BIT NOT NULL DEFAULT 0,
    descripcion NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.presentaciones_medicamentos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.presentaciones_medicamentos (
    presentacion_id INT IDENTITY(1,1) PRIMARY KEY,
    medicamento_id INT NOT NULL REFERENCES medicamentos(medicamento_id),
    forma_farmaceutica VARCHAR(50) NOT NULL, -- tableta, jarabe, ampolleta...
    concentracion VARCHAR(50) NULL,
    unidad_medida_id INT NULL REFERENCES unidades_medida(unidad_medida_id),
    contenido_por_envase INT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.interacciones_medicamentos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.interacciones_medicamentos (
    interaccion_id INT IDENTITY(1,1) PRIMARY KEY,
    medicamento_id_1 INT NOT NULL REFERENCES medicamentos(medicamento_id),
    medicamento_id_2 INT NOT NULL REFERENCES medicamentos(medicamento_id),
    nivel_riesgo VARCHAR(20) NOT NULL, -- leve, moderado, grave
    descripcion NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.recetas_medicas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.recetas_medicas (
    receta_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    doctor_id INT NOT NULL REFERENCES doctores(doctor_id),
    consulta_id INT NULL REFERENCES consultas(consulta_id),
    fecha_emision DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    indicaciones_generales NVARCHAR(300) NULL,
    vigente_hasta DATE NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.detalle_recetas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.detalle_recetas (
    detalle_receta_id INT IDENTITY(1,1) PRIMARY KEY,
    receta_id INT NOT NULL REFERENCES recetas_medicas(receta_id),
    presentacion_id INT NOT NULL REFERENCES presentaciones_medicamentos(presentacion_id),
    dosis VARCHAR(50) NOT NULL,
    frecuencia VARCHAR(50) NOT NULL,
    duracion_tratamiento VARCHAR(50) NULL,
    cantidad_total INT NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.proveedores', N'U') IS NULL
BEGIN
CREATE TABLE dbo.proveedores (
    proveedor_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_proveedor NVARCHAR(150) NOT NULL,
    rfc VARCHAR(20) NULL,
    telefono VARCHAR(20) NULL,
    correo VARCHAR(150) NULL,
    direccion NVARCHAR(250) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.lotes_medicamentos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.lotes_medicamentos (
    lote_id INT IDENTITY(1,1) PRIMARY KEY,
    presentacion_id INT NOT NULL REFERENCES presentaciones_medicamentos(presentacion_id),
    proveedor_id INT NOT NULL REFERENCES proveedores(proveedor_id),
    numero_lote VARCHAR(50) NOT NULL,
    fecha_fabricacion DATE NULL,
    fecha_caducidad DATE NOT NULL,
    costo_unitario DECIMAL(12,2) NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.inventario_farmacia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.inventario_farmacia (
    inventario_farmacia_id INT IDENTITY(1,1) PRIMARY KEY,
    almacen_id INT NOT NULL REFERENCES almacenes(almacen_id),
    lote_id INT NOT NULL REFERENCES lotes_medicamentos(lote_id),
    cantidad_disponible INT NOT NULL DEFAULT 0,
    cantidad_minima INT NOT NULL DEFAULT 0,
    ubicacion_anaquel VARCHAR(50) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.movimientos_inventario_farmacia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.movimientos_inventario_farmacia (
    movimiento_farmacia_id INT IDENTITY(1,1) PRIMARY KEY,
    inventario_farmacia_id INT NOT NULL REFERENCES inventario_farmacia(inventario_farmacia_id),
    tipo_movimiento_id INT NOT NULL REFERENCES tipos_movimiento_inventario(tipo_movimiento_id),
    cantidad INT NOT NULL,
    fecha_movimiento DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    referencia_documento VARCHAR(50) NULL,
    observaciones NVARCHAR(250) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.devoluciones_farmacia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.devoluciones_farmacia (
    devolucion_farmacia_id INT IDENTITY(1,1) PRIMARY KEY,
    lote_id INT NOT NULL REFERENCES lotes_medicamentos(lote_id),
    paciente_id INT NULL REFERENCES pacientes(paciente_id),
    motivo NVARCHAR(250) NOT NULL,
    cantidad INT NOT NULL,
    fecha_devolucion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.compras_farmacia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.compras_farmacia (
    compra_farmacia_id INT IDENTITY(1,1) PRIMARY KEY,
    proveedor_id INT NOT NULL REFERENCES proveedores(proveedor_id),
    almacen_id INT NOT NULL REFERENCES almacenes(almacen_id),
    fecha_compra DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    numero_factura VARCHAR(50) NULL,
    total DECIMAL(12,2) NOT NULL DEFAULT 0,
    estatus VARCHAR(20) NOT NULL DEFAULT 'pendiente',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.detalle_compras_farmacia', N'U') IS NULL
BEGIN
CREATE TABLE dbo.detalle_compras_farmacia (
    detalle_compra_farmacia_id INT IDENTITY(1,1) PRIMARY KEY,
    compra_farmacia_id INT NOT NULL REFERENCES compras_farmacia(compra_farmacia_id),
    presentacion_id INT NOT NULL REFERENCES presentaciones_medicamentos(presentacion_id),
    cantidad INT NOT NULL,
    costo_unitario DECIMAL(12,2) NOT NULL,
    subtotal DECIMAL(12,2) NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 9: INSUMOS / DESECHABLES / EQUIPAMIENTO MEDICO
   ============================================================================ */

IF OBJECT_ID(N'dbo.categorias_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.categorias_insumos (
    categoria_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    descripcion NVARCHAR(250) NULL,
    es_material_curacion BIT NOT NULL DEFAULT 0,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.fabricantes_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.fabricantes_insumos (
    fabricante_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(150) NOT NULL,
    pais_id INT NULL REFERENCES paises(pais_id),
    telefono VARCHAR(20) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.insumos_medicos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.insumos_medicos (
    insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    categoria_insumo_id INT NULL REFERENCES categorias_insumos(categoria_insumo_id),
    fabricante_insumo_id INT NULL REFERENCES fabricantes_insumos(fabricante_insumo_id),
    nombre NVARCHAR(150) NOT NULL, -- vendas, jeringas, gasas, guantes, etc.
    unidad_medida_id INT NULL REFERENCES unidades_medida(unidad_medida_id),
    es_desechable BIT NOT NULL DEFAULT 1,
    descripcion NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.proveedores_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.proveedores_insumos (
    proveedor_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre_proveedor NVARCHAR(150) NOT NULL,
    rfc VARCHAR(20) NULL,
    telefono VARCHAR(20) NULL,
    correo VARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.lotes_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.lotes_insumos (
    lote_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    insumo_id INT NOT NULL REFERENCES insumos_medicos(insumo_id),
    proveedor_insumo_id INT NOT NULL REFERENCES proveedores_insumos(proveedor_insumo_id),
    numero_lote VARCHAR(50) NOT NULL,
    fecha_fabricacion DATE NULL,
    fecha_caducidad DATE NULL,
    costo_unitario DECIMAL(12,2) NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.inventario_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.inventario_insumos (
    inventario_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    almacen_id INT NOT NULL REFERENCES almacenes(almacen_id),
    lote_insumo_id INT NOT NULL REFERENCES lotes_insumos(lote_insumo_id),
    cantidad_disponible INT NOT NULL DEFAULT 0,
    cantidad_minima INT NOT NULL DEFAULT 0,
    ubicacion_anaquel VARCHAR(50) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.movimientos_inventario_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.movimientos_inventario_insumos (
    movimiento_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    inventario_insumo_id INT NOT NULL REFERENCES inventario_insumos(inventario_insumo_id),
    tipo_movimiento_id INT NOT NULL REFERENCES tipos_movimiento_inventario(tipo_movimiento_id),
    cantidad INT NOT NULL,
    fecha_movimiento DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    referencia_documento VARCHAR(50) NULL,
    observaciones NVARCHAR(250) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.compras_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.compras_insumos (
    compra_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    proveedor_insumo_id INT NOT NULL REFERENCES proveedores_insumos(proveedor_insumo_id),
    almacen_id INT NOT NULL REFERENCES almacenes(almacen_id),
    fecha_compra DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    numero_factura VARCHAR(50) NULL,
    total DECIMAL(12,2) NOT NULL DEFAULT 0,
    estatus VARCHAR(20) NOT NULL DEFAULT 'pendiente',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.detalle_compras_insumos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.detalle_compras_insumos (
    detalle_compra_insumo_id INT IDENTITY(1,1) PRIMARY KEY,
    compra_insumo_id INT NOT NULL REFERENCES compras_insumos(compra_insumo_id),
    insumo_id INT NOT NULL REFERENCES insumos_medicos(insumo_id),
    cantidad INT NOT NULL,
    costo_unitario DECIMAL(12,2) NOT NULL,
    subtotal DECIMAL(12,2) NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.equipos_medicos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.equipos_medicos (
    equipo_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    area_id INT NULL REFERENCES areas(area_id),
    nombre_equipo NVARCHAR(150) NOT NULL,
    marca NVARCHAR(100) NULL,
    modelo VARCHAR(100) NULL,
    numero_serie VARCHAR(100) NULL,
    fecha_adquisicion DATE NULL,
    estatus VARCHAR(30) NOT NULL DEFAULT 'operativo', -- operativo, mantenimiento, baja
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.mantenimientos_equipos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.mantenimientos_equipos (
    mantenimiento_id INT IDENTITY(1,1) PRIMARY KEY,
    equipo_id INT NOT NULL REFERENCES equipos_medicos(equipo_id),
    tipo_mantenimiento VARCHAR(30) NOT NULL, -- preventivo, correctivo
    fecha_mantenimiento DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    tecnico_responsable NVARCHAR(150) NULL,
    costo DECIMAL(12,2) NULL,
    observaciones NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   MODULO 10: ADMINISTRACION Y FACTURACION
   ============================================================================ */

IF OBJECT_ID(N'dbo.servicios_hospitalarios', N'U') IS NULL
BEGIN
CREATE TABLE dbo.servicios_hospitalarios (
    servicio_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NULL REFERENCES hospitales(hospital_id),
    nombre_servicio NVARCHAR(150) NOT NULL,
    categoria VARCHAR(50) NULL, -- consulta, laboratorio, hospitalizacion, cirugia
    descripcion NVARCHAR(300) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.precios_servicios', N'U') IS NULL
BEGIN
CREATE TABLE dbo.precios_servicios (
    precio_servicio_id INT IDENTITY(1,1) PRIMARY KEY,
    servicio_id INT NOT NULL REFERENCES servicios_hospitalarios(servicio_id),
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    precio DECIMAL(12,2) NOT NULL,
    moneda_id INT NULL REFERENCES monedas(moneda_id),
    vigente_desde DATE NOT NULL,
    vigente_hasta DATE NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.convenios_empresariales', N'U') IS NULL
BEGIN
CREATE TABLE dbo.convenios_empresariales (
    convenio_id INT IDENTITY(1,1) PRIMARY KEY,
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    nombre_empresa NVARCHAR(150) NOT NULL,
    rfc VARCHAR(20) NULL,
    descuento_porcentaje DECIMAL(5,2) NOT NULL DEFAULT 0,
    fecha_inicio DATE NOT NULL,
    fecha_fin DATE NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.cuentas_pacientes', N'U') IS NULL
BEGIN
CREATE TABLE dbo.cuentas_pacientes (
    cuenta_paciente_id INT IDENTITY(1,1) PRIMARY KEY,
    paciente_id INT NOT NULL REFERENCES pacientes(paciente_id),
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    admision_id INT NULL REFERENCES admisiones(admision_id),
    fecha_apertura DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    saldo_actual DECIMAL(12,2) NOT NULL DEFAULT 0,
    estatus VARCHAR(20) NOT NULL DEFAULT 'abierta',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.cargos_cuenta_paciente', N'U') IS NULL
BEGIN
CREATE TABLE dbo.cargos_cuenta_paciente (
    cargo_id INT IDENTITY(1,1) PRIMARY KEY,
    cuenta_paciente_id INT NOT NULL REFERENCES cuentas_pacientes(cuenta_paciente_id),
    servicio_id INT NULL REFERENCES servicios_hospitalarios(servicio_id),
    descripcion NVARCHAR(250) NOT NULL,
    cantidad INT NOT NULL DEFAULT 1,
    precio_unitario DECIMAL(12,2) NOT NULL,
    subtotal DECIMAL(12,2) NOT NULL,
    fecha_cargo DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.metodos_pago', N'U') IS NULL
BEGIN
CREATE TABLE dbo.metodos_pago (
    metodo_pago_id INT IDENTITY(1,1) PRIMARY KEY,
    nombre NVARCHAR(50) NOT NULL, -- efectivo, tarjeta, transferencia, seguro
    requiere_referencia BIT NOT NULL DEFAULT 0,
    descripcion NVARCHAR(150) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.facturas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.facturas (
    factura_id INT IDENTITY(1,1) PRIMARY KEY,
    cuenta_paciente_id INT NOT NULL REFERENCES cuentas_pacientes(cuenta_paciente_id),
    hospital_id INT NOT NULL REFERENCES hospitales(hospital_id),
    folio_fiscal VARCHAR(50) NULL,
    fecha_emision DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    subtotal DECIMAL(12,2) NOT NULL DEFAULT 0,
    impuestos DECIMAL(12,2) NOT NULL DEFAULT 0,
    total DECIMAL(12,2) NOT NULL DEFAULT 0,
    estatus VARCHAR(20) NOT NULL DEFAULT 'emitida',
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.detalle_facturas', N'U') IS NULL
BEGIN
CREATE TABLE dbo.detalle_facturas (
    detalle_factura_id INT IDENTITY(1,1) PRIMARY KEY,
    factura_id INT NOT NULL REFERENCES facturas(factura_id),
    cargo_id INT NULL REFERENCES cargos_cuenta_paciente(cargo_id),
    descripcion NVARCHAR(250) NOT NULL,
    cantidad INT NOT NULL DEFAULT 1,
    precio_unitario DECIMAL(12,2) NOT NULL,
    subtotal DECIMAL(12,2) NOT NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

IF OBJECT_ID(N'dbo.pagos', N'U') IS NULL
BEGIN
CREATE TABLE dbo.pagos (
    pago_id INT IDENTITY(1,1) PRIMARY KEY,
    factura_id INT NOT NULL REFERENCES facturas(factura_id),
    metodo_pago_id INT NOT NULL REFERENCES metodos_pago(metodo_pago_id),
    monto DECIMAL(12,2) NOT NULL,
    fecha_pago DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    referencia_transaccion VARCHAR(100) NULL,
    fecha_creacion DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    fecha_modificacion DATETIME2 NULL,
    creado_por INT NULL REFERENCES usuarios(usuario_id),
    modificado_por INT NULL REFERENCES usuarios(usuario_id),
    activo BIT NOT NULL DEFAULT 1
);
END;
GO

/* ============================================================================
   FIN DEL ESQUEMA ORIGINAL / INICIO DE MEJORAS
   ============================================================================ */


GO
/* MEJORAS TRANSACCIONALES. No incluye reglas nuevas de unicidad. */
SET NOCOUNT ON;
SET XACT_ABORT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET ARITHABORT ON;
SET NUMERIC_ROUNDABORT OFF;
IF (SELECT compatibility_level FROM sys.databases WHERE database_id=DB_ID())<130
    THROW 51000,N'Se requiere compatibilidad 130 o superior (SQL Server 2016).',1;
IF (SELECT CONVERT(INT,value_in_use) FROM sys.configurations WHERE name=N'nested triggers')<>1
    THROW 51000,N'Esta implementacion necesita nested triggers habilitado. No se cambia la configuracion del servidor automaticamente.',1;
BEGIN TRY
    BEGIN TRANSACTION;
    DECLARE @bloqueo INT;
    EXEC @bloqueo=sys.sp_getapplock @Resource=N'HospitalDB:mejoras',@LockMode='Exclusive',@LockOwner='Transaction',@LockTimeout=15000;
    IF @bloqueo<0 THROW 51000,N'No fue posible bloquear la instalacion de mejoras; intente nuevamente.',1;
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.usuarios'', N''rol_id'') IS NULL
    ALTER TABLE dbo.usuarios ADD rol_id INT NULL;';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.foreign_keys WHERE parent_object_id=OBJECT_ID(N''dbo.usuarios'') AND name=N''FK_usuarios_rol'') ALTER TABLE dbo.usuarios WITH CHECK ADD CONSTRAINT FK_usuarios_rol FOREIGN KEY(rol_id) REFERENCES dbo.roles(rol_id);';
    EXEC sys.sp_executesql N'IF OBJECT_ID(N''dbo.usuarios_roles'',N''U'') IS NOT NULL EXEC sys.sp_executesql N''IF EXISTS (
    SELECT usuario_id FROM dbo.usuarios_roles WITH (UPDLOCK,HOLDLOCK)
    WHERE activo=1 GROUP BY usuario_id HAVING COUNT(DISTINCT rol_id)>1
) THROW 51204,N''''Hay usuarios con varios roles activos distintos. Asigne un solo rol activo antes de migrar; no se ha elegido ninguno automaticamente.'''',1;
IF EXISTS (
    SELECT 1 FROM dbo.usuarios AS u WITH (UPDLOCK,HOLDLOCK)
    JOIN dbo.usuarios_roles AS r WITH (UPDLOCK,HOLDLOCK) ON r.usuario_id=u.usuario_id
    WHERE r.activo=1 AND u.rol_id IS NOT NULL AND u.rol_id<>r.rol_id
) THROW 51204,N''''El rol actual del usuario no coincide con su asignacion anterior. Resuelva la diferencia antes de migrar.'''',1;
UPDATE u SET rol_id=r.rol_id FROM dbo.usuarios AS u
JOIN (SELECT usuario_id,MAX(rol_id) AS rol_id FROM dbo.usuarios_roles WHERE activo=1 GROUP BY usuario_id) AS r
ON r.usuario_id=u.usuario_id WHERE u.rol_id IS NULL;
INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle)
SELECT NULL,''''usuarios_roles'''',r.usuarios_roles_id,''''DELETE'''',
    (SELECT N''''Sustitucion de usuarios_roles por usuarios.rol_id'''' AS motivo,
      ORIGINAL_LOGIN() AS login_sql,
      JSON_QUERY((SELECT r.* FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS antes,
      NULL AS despues FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)
FROM dbo.usuarios_roles AS r;
DROP TABLE dbo.usuarios_roles;'';';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.usuarios'') AND name=N''IX_usuarios_rol_id'') CREATE INDEX IX_usuarios_rol_id ON dbo.usuarios(rol_id);';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.estatus_citas'', N''bloquea_agenda'') IS NULL
    ALTER TABLE dbo.estatus_citas ADD bloquea_agenda BIT NOT NULL CONSTRAINT DF_estatus_citas_bloquea DEFAULT 1 WITH VALUES;';
    EXEC sys.sp_executesql N'UPDATE dbo.estatus_citas SET bloquea_agenda=0 WHERE LOWER(LTRIM(RTRIM(nombre))) IN (N''cancelada'',N''cancelado'') AND bloquea_agenda=1 AND NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class=0 AND name=N''HospitalDB_mejoras_version'');';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.citas'', N''duracion_minutos'') IS NULL
    ALTER TABLE dbo.citas ADD duracion_minutos INT NULL;';
    EXEC sys.sp_executesql N'UPDATE c SET duracion_minutos=t.duracion_minutos FROM dbo.citas AS c JOIN dbo.tipos_cita AS t ON t.tipo_cita_id=c.tipo_cita_id WHERE c.duracion_minutos IS NULL;';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.citas'',N''fecha_hora_fin'') IS NULL ALTER TABLE dbo.citas ADD fecha_hora_fin AS (DATEADD(MINUTE,duracion_minutos,fecha_hora)) PERSISTED;';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.detalle_ordenes_medicas'', N''estudio_lab_id'') IS NULL
    ALTER TABLE dbo.detalle_ordenes_medicas ADD estudio_lab_id INT NULL CONSTRAINT FK_detalle_orden_estudio_lab_id REFERENCES dbo.estudios_laboratorio(estudio_lab_id);';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.detalle_ordenes_medicas'', N''estudio_img_id'') IS NULL
    ALTER TABLE dbo.detalle_ordenes_medicas ADD estudio_img_id INT NULL CONSTRAINT FK_detalle_orden_estudio_img_id REFERENCES dbo.estudios_imagenologia(estudio_img_id);';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.detalle_ordenes_medicas'', N''receta_id'') IS NULL
    ALTER TABLE dbo.detalle_ordenes_medicas ADD receta_id INT NULL CONSTRAINT FK_detalle_orden_receta_id REFERENCES dbo.recetas_medicas(receta_id);';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.detalle_ordenes_medicas'', N''procedimiento_id'') IS NULL
    ALTER TABLE dbo.detalle_ordenes_medicas ADD procedimiento_id INT NULL CONSTRAINT FK_detalle_orden_procedimiento_id REFERENCES dbo.procedimientos_medicos(procedimiento_id);';
    EXEC sys.sp_executesql N'IF COL_LENGTH(N''dbo.detalle_ordenes_medicas'',N''referencia_id'') IS NOT NULL EXEC sys.sp_executesql N''IF COL_LENGTH(N''''dbo.detalle_ordenes_medicas'''',N''''referencia_id'''') IS NOT NULL
BEGIN
    IF EXISTS (
        SELECT 1 FROM dbo.detalle_ordenes_medicas AS d
        JOIN dbo.ordenes_medicas AS o ON o.orden_id=d.orden_id
        WHERE (d.referencia_id IS NOT NULL AND
               LOWER(LTRIM(RTRIM(COALESCE(d.referencia_tipo,o.tipo_orden)))) NOT IN
               (''''laboratorio'''',''''imagen'''',''''imagenologia'''',''''medicamento'''',''''receta'''',''''procedimiento''''))
           OR (d.referencia_id IS NULL AND d.referencia_tipo IS NOT NULL)
    ) THROW 51001, N''''Hay referencias de ordenes sin tipo reconocible o sin identificador. Revisarlas antes de migrar.'''', 1;
    UPDATE d SET
        estudio_lab_id=CASE WHEN x.tipo=''''laboratorio'''' THEN d.referencia_id ELSE d.estudio_lab_id END,
        estudio_img_id=CASE WHEN x.tipo IN (''''imagen'''',''''imagenologia'''') THEN d.referencia_id ELSE d.estudio_img_id END,
        receta_id=CASE WHEN x.tipo IN (''''medicamento'''',''''receta'''') THEN d.referencia_id ELSE d.receta_id END,
        procedimiento_id=CASE WHEN x.tipo=''''procedimiento'''' THEN d.referencia_id ELSE d.procedimiento_id END
    FROM dbo.detalle_ordenes_medicas AS d
    JOIN dbo.ordenes_medicas AS o ON o.orden_id=d.orden_id
    CROSS APPLY (SELECT LOWER(LTRIM(RTRIM(COALESCE(d.referencia_tipo,o.tipo_orden)))) AS tipo) AS x
    WHERE d.referencia_id IS NOT NULL;
    ALTER TABLE dbo.detalle_ordenes_medicas DROP COLUMN referencia_id, referencia_tipo;
END;'';';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_ordenes_medicas_una_referencia'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_ordenes_medicas''))
    ALTER TABLE dbo.detalle_ordenes_medicas WITH CHECK ADD CONSTRAINT CK_detalle_ordenes_medicas_una_referencia CHECK ((CASE WHEN estudio_lab_id IS NULL THEN 0 ELSE 1 END + CASE WHEN estudio_img_id IS NULL THEN 0 ELSE 1 END + CASE WHEN receta_id IS NULL THEN 0 ELSE 1 END + CASE WHEN procedimiento_id IS NULL THEN 0 ELSE 1 END)<=1);';
    EXEC sys.sp_executesql N'IF COLUMNPROPERTY(OBJECT_ID(N''dbo.detalle_compras_farmacia''), N''subtotal'', ''IsComputed'')=0
BEGIN
    DECLARE @dc sysname, @sql nvarchar(max);
    SELECT @dc=d.name FROM sys.default_constraints AS d
    JOIN sys.columns AS c ON c.object_id=d.parent_object_id AND c.column_id=d.parent_column_id
    WHERE d.parent_object_id=OBJECT_ID(N''dbo.detalle_compras_farmacia'') AND c.name=N''subtotal'';
    IF @dc IS NOT NULL
    BEGIN
        SET @sql=N''ALTER TABLE dbo.detalle_compras_farmacia DROP CONSTRAINT ''+QUOTENAME(@dc);
        EXEC sys.sp_executesql @sql;
    END;
    ALTER TABLE dbo.detalle_compras_farmacia DROP COLUMN subtotal;
    ALTER TABLE dbo.detalle_compras_farmacia ADD subtotal AS (CONVERT(DECIMAL(12,2), cantidad*costo_unitario)) PERSISTED;
END;';
    EXEC sys.sp_executesql N'IF COLUMNPROPERTY(OBJECT_ID(N''dbo.detalle_compras_insumos''), N''subtotal'', ''IsComputed'')=0
BEGIN
    DECLARE @dc sysname, @sql nvarchar(max);
    SELECT @dc=d.name FROM sys.default_constraints AS d
    JOIN sys.columns AS c ON c.object_id=d.parent_object_id AND c.column_id=d.parent_column_id
    WHERE d.parent_object_id=OBJECT_ID(N''dbo.detalle_compras_insumos'') AND c.name=N''subtotal'';
    IF @dc IS NOT NULL
    BEGIN
        SET @sql=N''ALTER TABLE dbo.detalle_compras_insumos DROP CONSTRAINT ''+QUOTENAME(@dc);
        EXEC sys.sp_executesql @sql;
    END;
    ALTER TABLE dbo.detalle_compras_insumos DROP COLUMN subtotal;
    ALTER TABLE dbo.detalle_compras_insumos ADD subtotal AS (CONVERT(DECIMAL(12,2), cantidad*costo_unitario)) PERSISTED;
END;';
    EXEC sys.sp_executesql N'IF COLUMNPROPERTY(OBJECT_ID(N''dbo.cargos_cuenta_paciente''), N''subtotal'', ''IsComputed'')=0
BEGIN
    DECLARE @dc sysname, @sql nvarchar(max);
    SELECT @dc=d.name FROM sys.default_constraints AS d
    JOIN sys.columns AS c ON c.object_id=d.parent_object_id AND c.column_id=d.parent_column_id
    WHERE d.parent_object_id=OBJECT_ID(N''dbo.cargos_cuenta_paciente'') AND c.name=N''subtotal'';
    IF @dc IS NOT NULL
    BEGIN
        SET @sql=N''ALTER TABLE dbo.cargos_cuenta_paciente DROP CONSTRAINT ''+QUOTENAME(@dc);
        EXEC sys.sp_executesql @sql;
    END;
    ALTER TABLE dbo.cargos_cuenta_paciente DROP COLUMN subtotal;
    ALTER TABLE dbo.cargos_cuenta_paciente ADD subtotal AS (CONVERT(DECIMAL(12,2), cantidad*precio_unitario)) PERSISTED;
END;';
    EXEC sys.sp_executesql N'IF COLUMNPROPERTY(OBJECT_ID(N''dbo.detalle_facturas''), N''subtotal'', ''IsComputed'')=0
BEGIN
    DECLARE @dc sysname, @sql nvarchar(max);
    SELECT @dc=d.name FROM sys.default_constraints AS d
    JOIN sys.columns AS c ON c.object_id=d.parent_object_id AND c.column_id=d.parent_column_id
    WHERE d.parent_object_id=OBJECT_ID(N''dbo.detalle_facturas'') AND c.name=N''subtotal'';
    IF @dc IS NOT NULL
    BEGIN
        SET @sql=N''ALTER TABLE dbo.detalle_facturas DROP CONSTRAINT ''+QUOTENAME(@dc);
        EXEC sys.sp_executesql @sql;
    END;
    ALTER TABLE dbo.detalle_facturas DROP COLUMN subtotal;
    ALTER TABLE dbo.detalle_facturas ADD subtotal AS (CONVERT(DECIMAL(12,2), cantidad*precio_unitario)) PERSISTED;
END;';
    EXEC sys.sp_executesql N'IF COLUMNPROPERTY(OBJECT_ID(N''dbo.nominas''), N''neto_pagar'', ''IsComputed'')=0
BEGIN
    DECLARE @dc sysname, @sql nvarchar(max);
    SELECT @dc=d.name FROM sys.default_constraints AS d
    JOIN sys.columns AS c ON c.object_id=d.parent_object_id AND c.column_id=d.parent_column_id
    WHERE d.parent_object_id=OBJECT_ID(N''dbo.nominas'') AND c.name=N''neto_pagar'';
    IF @dc IS NOT NULL
    BEGIN
        SET @sql=N''ALTER TABLE dbo.nominas DROP CONSTRAINT ''+QUOTENAME(@dc);
        EXEC sys.sp_executesql @sql;
    END;
    ALTER TABLE dbo.nominas DROP COLUMN neto_pagar;
    ALTER TABLE dbo.nominas ADD neto_pagar AS (CONVERT(DECIMAL(12,2), percepciones-deducciones)) PERSISTED;
END;';
    EXEC sys.sp_executesql N'IF COLUMNPROPERTY(OBJECT_ID(N''dbo.facturas''), N''total'', ''IsComputed'')=0
BEGIN
    DECLARE @dc sysname, @sql nvarchar(max);
    SELECT @dc=d.name FROM sys.default_constraints AS d
    JOIN sys.columns AS c ON c.object_id=d.parent_object_id AND c.column_id=d.parent_column_id
    WHERE d.parent_object_id=OBJECT_ID(N''dbo.facturas'') AND c.name=N''total'';
    IF @dc IS NOT NULL
    BEGIN
        SET @sql=N''ALTER TABLE dbo.facturas DROP CONSTRAINT ''+QUOTENAME(@dc);
        EXEC sys.sp_executesql @sql;
    END;
    ALTER TABLE dbo.facturas DROP COLUMN total;
    ALTER TABLE dbo.facturas ADD total AS (CONVERT(DECIMAL(12,2), subtotal+impuestos)) PERSISTED;
END;';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_edificios_num_pisos'' AND parent_object_id=OBJECT_ID(N''dbo.edificios''))
    ALTER TABLE dbo.edificios WITH CHECK ADD CONSTRAINT CK_edificios_num_pisos CHECK (num_pisos>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_consultorios_capacidad'' AND parent_object_id=OBJECT_ID(N''dbo.consultorios''))
    ALTER TABLE dbo.consultorios WITH CHECK ADD CONSTRAINT CK_consultorios_capacidad CHECK (capacidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_habitaciones_capacidad_camas'' AND parent_object_id=OBJECT_ID(N''dbo.habitaciones''))
    ALTER TABLE dbo.habitaciones WITH CHECK ADD CONSTRAINT CK_habitaciones_capacidad_camas CHECK (capacidad_camas>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_tipos_contrato_duracion_meses'' AND parent_object_id=OBJECT_ID(N''dbo.tipos_contrato''))
    ALTER TABLE dbo.tipos_contrato WITH CHECK ADD CONSTRAINT CK_tipos_contrato_duracion_meses CHECK (duracion_meses>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_doctores_anos_experiencia'' AND parent_object_id=OBJECT_ID(N''dbo.doctores''))
    ALTER TABLE dbo.doctores WITH CHECK ADD CONSTRAINT CK_doctores_anos_experiencia CHECK (anos_experiencia>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_contratos_laborales_salario_base'' AND parent_object_id=OBJECT_ID(N''dbo.contratos_laborales''))
    ALTER TABLE dbo.contratos_laborales WITH CHECK ADD CONSTRAINT CK_contratos_laborales_salario_base CHECK (salario_base>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_contratos_laborales_fecha_inicio_fecha_fin'' AND parent_object_id=OBJECT_ID(N''dbo.contratos_laborales''))
    ALTER TABLE dbo.contratos_laborales WITH CHECK ADD CONSTRAINT CK_contratos_laborales_fecha_inicio_fecha_fin CHECK (fecha_fin IS NULL OR fecha_inicio IS NULL OR fecha_fin>=fecha_inicio);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_nominas_percepciones'' AND parent_object_id=OBJECT_ID(N''dbo.nominas''))
    ALTER TABLE dbo.nominas WITH CHECK ADD CONSTRAINT CK_nominas_percepciones CHECK (percepciones>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_nominas_deducciones'' AND parent_object_id=OBJECT_ID(N''dbo.nominas''))
    ALTER TABLE dbo.nominas WITH CHECK ADD CONSTRAINT CK_nominas_deducciones CHECK (deducciones>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_nominas_periodo_inicio_periodo_fin'' AND parent_object_id=OBJECT_ID(N''dbo.nominas''))
    ALTER TABLE dbo.nominas WITH CHECK ADD CONSTRAINT CK_nominas_periodo_inicio_periodo_fin CHECK (periodo_fin IS NULL OR periodo_inicio IS NULL OR periodo_fin>=periodo_inicio);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_vacaciones_permisos_fecha_inicio_fecha_fin'' AND parent_object_id=OBJECT_ID(N''dbo.vacaciones_permisos''))
    ALTER TABLE dbo.vacaciones_permisos WITH CHECK ADD CONSTRAINT CK_vacaciones_permisos_fecha_inicio_fecha_fin CHECK (fecha_fin IS NULL OR fecha_inicio IS NULL OR fecha_fin>=fecha_inicio);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_capacitaciones_horas_duracion'' AND parent_object_id=OBJECT_ID(N''dbo.capacitaciones''))
    ALTER TABLE dbo.capacitaciones WITH CHECK ADD CONSTRAINT CK_capacitaciones_horas_duracion CHECK (horas_duracion>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_capacitaciones_fecha_inicio_fecha_fin'' AND parent_object_id=OBJECT_ID(N''dbo.capacitaciones''))
    ALTER TABLE dbo.capacitaciones WITH CHECK ADD CONSTRAINT CK_capacitaciones_fecha_inicio_fecha_fin CHECK (fecha_fin IS NULL OR fecha_inicio IS NULL OR fecha_fin>=fecha_inicio);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_polizas_seguro_monto_cobertura'' AND parent_object_id=OBJECT_ID(N''dbo.polizas_seguro''))
    ALTER TABLE dbo.polizas_seguro WITH CHECK ADD CONSTRAINT CK_polizas_seguro_monto_cobertura CHECK (monto_cobertura>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_polizas_seguro_fecha_inicio_fecha_vencimiento'' AND parent_object_id=OBJECT_ID(N''dbo.polizas_seguro''))
    ALTER TABLE dbo.polizas_seguro WITH CHECK ADD CONSTRAINT CK_polizas_seguro_fecha_inicio_fecha_vencimiento CHECK (fecha_vencimiento IS NULL OR fecha_inicio IS NULL OR fecha_vencimiento>=fecha_inicio);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_tipos_cita_duracion_minutos'' AND parent_object_id=OBJECT_ID(N''dbo.tipos_cita''))
    ALTER TABLE dbo.tipos_cita WITH CHECK ADD CONSTRAINT CK_tipos_cita_duracion_minutos CHECK (duracion_minutos>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_hospitalizaciones_fecha_ingreso_fecha_egreso'' AND parent_object_id=OBJECT_ID(N''dbo.hospitalizaciones''))
    ALTER TABLE dbo.hospitalizaciones WITH CHECK ADD CONSTRAINT CK_hospitalizaciones_fecha_ingreso_fecha_egreso CHECK (fecha_egreso IS NULL OR fecha_ingreso IS NULL OR fecha_egreso>=fecha_ingreso);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_tipos_cirugia_duracion_estimada_min'' AND parent_object_id=OBJECT_ID(N''dbo.tipos_cirugia''))
    ALTER TABLE dbo.tipos_cirugia WITH CHECK ADD CONSTRAINT CK_tipos_cirugia_duracion_estimada_min CHECK (duracion_estimada_min>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_cirugias_fecha_hora_inicio_fecha_hora_fin'' AND parent_object_id=OBJECT_ID(N''dbo.cirugias''))
    ALTER TABLE dbo.cirugias WITH CHECK ADD CONSTRAINT CK_cirugias_fecha_hora_inicio_fecha_hora_fin CHECK (fecha_hora_fin IS NULL OR fecha_hora_inicio IS NULL OR fecha_hora_fin>=fecha_hora_inicio);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_estudios_laboratorio_fecha_solicitud_fecha_toma_muestra'' AND parent_object_id=OBJECT_ID(N''dbo.estudios_laboratorio''))
    ALTER TABLE dbo.estudios_laboratorio WITH CHECK ADD CONSTRAINT CK_estudios_laboratorio_fecha_solicitud_fecha_toma_muestra CHECK (fecha_toma_muestra IS NULL OR fecha_solicitud IS NULL OR fecha_toma_muestra>=fecha_solicitud);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_estudios_imagenologia_fecha_solicitud_fecha_realizacion'' AND parent_object_id=OBJECT_ID(N''dbo.estudios_imagenologia''))
    ALTER TABLE dbo.estudios_imagenologia WITH CHECK ADD CONSTRAINT CK_estudios_imagenologia_fecha_solicitud_fecha_realizacion CHECK (fecha_realizacion IS NULL OR fecha_solicitud IS NULL OR fecha_realizacion>=fecha_solicitud);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_ordenes_medicas_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_ordenes_medicas''))
    ALTER TABLE dbo.detalle_ordenes_medicas WITH CHECK ADD CONSTRAINT CK_detalle_ordenes_medicas_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_presentaciones_medicamentos_contenido_por_envase'' AND parent_object_id=OBJECT_ID(N''dbo.presentaciones_medicamentos''))
    ALTER TABLE dbo.presentaciones_medicamentos WITH CHECK ADD CONSTRAINT CK_presentaciones_medicamentos_contenido_por_envase CHECK (contenido_por_envase>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_recetas_cantidad_total'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_recetas''))
    ALTER TABLE dbo.detalle_recetas WITH CHECK ADD CONSTRAINT CK_detalle_recetas_cantidad_total CHECK (cantidad_total>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_lotes_medicamentos_costo_unitario'' AND parent_object_id=OBJECT_ID(N''dbo.lotes_medicamentos''))
    ALTER TABLE dbo.lotes_medicamentos WITH CHECK ADD CONSTRAINT CK_lotes_medicamentos_costo_unitario CHECK (costo_unitario>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_lotes_medicamentos_fecha_fabricacion_fecha_caducidad'' AND parent_object_id=OBJECT_ID(N''dbo.lotes_medicamentos''))
    ALTER TABLE dbo.lotes_medicamentos WITH CHECK ADD CONSTRAINT CK_lotes_medicamentos_fecha_fabricacion_fecha_caducidad CHECK (fecha_caducidad IS NULL OR fecha_fabricacion IS NULL OR fecha_caducidad>=fecha_fabricacion);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_inventario_farmacia_cantidad_disponible'' AND parent_object_id=OBJECT_ID(N''dbo.inventario_farmacia''))
    ALTER TABLE dbo.inventario_farmacia WITH CHECK ADD CONSTRAINT CK_inventario_farmacia_cantidad_disponible CHECK (cantidad_disponible>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_inventario_farmacia_cantidad_minima'' AND parent_object_id=OBJECT_ID(N''dbo.inventario_farmacia''))
    ALTER TABLE dbo.inventario_farmacia WITH CHECK ADD CONSTRAINT CK_inventario_farmacia_cantidad_minima CHECK (cantidad_minima>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_movimientos_inventario_farmacia_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.movimientos_inventario_farmacia''))
    ALTER TABLE dbo.movimientos_inventario_farmacia WITH CHECK ADD CONSTRAINT CK_movimientos_inventario_farmacia_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_devoluciones_farmacia_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.devoluciones_farmacia''))
    ALTER TABLE dbo.devoluciones_farmacia WITH CHECK ADD CONSTRAINT CK_devoluciones_farmacia_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_compras_farmacia_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_compras_farmacia''))
    ALTER TABLE dbo.detalle_compras_farmacia WITH CHECK ADD CONSTRAINT CK_detalle_compras_farmacia_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_compras_farmacia_costo_unitario'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_compras_farmacia''))
    ALTER TABLE dbo.detalle_compras_farmacia WITH CHECK ADD CONSTRAINT CK_detalle_compras_farmacia_costo_unitario CHECK (costo_unitario>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_lotes_insumos_costo_unitario'' AND parent_object_id=OBJECT_ID(N''dbo.lotes_insumos''))
    ALTER TABLE dbo.lotes_insumos WITH CHECK ADD CONSTRAINT CK_lotes_insumos_costo_unitario CHECK (costo_unitario>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_lotes_insumos_fecha_fabricacion_fecha_caducidad'' AND parent_object_id=OBJECT_ID(N''dbo.lotes_insumos''))
    ALTER TABLE dbo.lotes_insumos WITH CHECK ADD CONSTRAINT CK_lotes_insumos_fecha_fabricacion_fecha_caducidad CHECK (fecha_caducidad IS NULL OR fecha_fabricacion IS NULL OR fecha_caducidad>=fecha_fabricacion);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_inventario_insumos_cantidad_disponible'' AND parent_object_id=OBJECT_ID(N''dbo.inventario_insumos''))
    ALTER TABLE dbo.inventario_insumos WITH CHECK ADD CONSTRAINT CK_inventario_insumos_cantidad_disponible CHECK (cantidad_disponible>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_inventario_insumos_cantidad_minima'' AND parent_object_id=OBJECT_ID(N''dbo.inventario_insumos''))
    ALTER TABLE dbo.inventario_insumos WITH CHECK ADD CONSTRAINT CK_inventario_insumos_cantidad_minima CHECK (cantidad_minima>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_movimientos_inventario_insumos_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.movimientos_inventario_insumos''))
    ALTER TABLE dbo.movimientos_inventario_insumos WITH CHECK ADD CONSTRAINT CK_movimientos_inventario_insumos_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_compras_insumos_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_compras_insumos''))
    ALTER TABLE dbo.detalle_compras_insumos WITH CHECK ADD CONSTRAINT CK_detalle_compras_insumos_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_compras_insumos_costo_unitario'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_compras_insumos''))
    ALTER TABLE dbo.detalle_compras_insumos WITH CHECK ADD CONSTRAINT CK_detalle_compras_insumos_costo_unitario CHECK (costo_unitario>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_mantenimientos_equipos_costo'' AND parent_object_id=OBJECT_ID(N''dbo.mantenimientos_equipos''))
    ALTER TABLE dbo.mantenimientos_equipos WITH CHECK ADD CONSTRAINT CK_mantenimientos_equipos_costo CHECK (costo>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_precios_servicios_precio'' AND parent_object_id=OBJECT_ID(N''dbo.precios_servicios''))
    ALTER TABLE dbo.precios_servicios WITH CHECK ADD CONSTRAINT CK_precios_servicios_precio CHECK (precio>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_precios_servicios_vigente_desde_vigente_hasta'' AND parent_object_id=OBJECT_ID(N''dbo.precios_servicios''))
    ALTER TABLE dbo.precios_servicios WITH CHECK ADD CONSTRAINT CK_precios_servicios_vigente_desde_vigente_hasta CHECK (vigente_hasta IS NULL OR vigente_desde IS NULL OR vigente_hasta>=vigente_desde);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_convenios_empresariales_fecha_inicio_fecha_fin'' AND parent_object_id=OBJECT_ID(N''dbo.convenios_empresariales''))
    ALTER TABLE dbo.convenios_empresariales WITH CHECK ADD CONSTRAINT CK_convenios_empresariales_fecha_inicio_fecha_fin CHECK (fecha_fin IS NULL OR fecha_inicio IS NULL OR fecha_fin>=fecha_inicio);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_cargos_cuenta_paciente_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.cargos_cuenta_paciente''))
    ALTER TABLE dbo.cargos_cuenta_paciente WITH CHECK ADD CONSTRAINT CK_cargos_cuenta_paciente_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_cargos_cuenta_paciente_precio_unitario'' AND parent_object_id=OBJECT_ID(N''dbo.cargos_cuenta_paciente''))
    ALTER TABLE dbo.cargos_cuenta_paciente WITH CHECK ADD CONSTRAINT CK_cargos_cuenta_paciente_precio_unitario CHECK (precio_unitario>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_facturas_impuestos'' AND parent_object_id=OBJECT_ID(N''dbo.facturas''))
    ALTER TABLE dbo.facturas WITH CHECK ADD CONSTRAINT CK_facturas_impuestos CHECK (impuestos>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_facturas_cantidad'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_facturas''))
    ALTER TABLE dbo.detalle_facturas WITH CHECK ADD CONSTRAINT CK_detalle_facturas_cantidad CHECK (cantidad>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_detalle_facturas_precio_unitario'' AND parent_object_id=OBJECT_ID(N''dbo.detalle_facturas''))
    ALTER TABLE dbo.detalle_facturas WITH CHECK ADD CONSTRAINT CK_detalle_facturas_precio_unitario CHECK (precio_unitario>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_pagos_monto'' AND parent_object_id=OBJECT_ID(N''dbo.pagos''))
    ALTER TABLE dbo.pagos WITH CHECK ADD CONSTRAINT CK_pagos_monto CHECK (monto>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_citas_duracion'' AND parent_object_id=OBJECT_ID(N''dbo.citas''))
    ALTER TABLE dbo.citas WITH CHECK ADD CONSTRAINT CK_citas_duracion CHECK (duracion_minutos IS NULL OR duracion_minutos>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_tipos_movimiento_inventario_signo'' AND parent_object_id=OBJECT_ID(N''dbo.tipos_movimiento_inventario''))
    ALTER TABLE dbo.tipos_movimiento_inventario WITH CHECK ADD CONSTRAINT CK_tipos_movimiento_inventario_signo CHECK (afecta_signo IN (-1,1));';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_convenios_empresariales_descuento'' AND parent_object_id=OBJECT_ID(N''dbo.convenios_empresariales''))
    ALTER TABLE dbo.convenios_empresariales WITH CHECK ADD CONSTRAINT CK_convenios_empresariales_descuento CHECK (descuento_porcentaje BETWEEN 0 AND 100);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_signos_vitales_saturacion'' AND parent_object_id=OBJECT_ID(N''dbo.signos_vitales''))
    ALTER TABLE dbo.signos_vitales WITH CHECK ADD CONSTRAINT CK_signos_vitales_saturacion CHECK (saturacion_oxigeno BETWEEN 0 AND 100);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_signos_vitales_peso'' AND parent_object_id=OBJECT_ID(N''dbo.signos_vitales''))
    ALTER TABLE dbo.signos_vitales WITH CHECK ADD CONSTRAINT CK_signos_vitales_peso CHECK (peso>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_signos_vitales_talla'' AND parent_object_id=OBJECT_ID(N''dbo.signos_vitales''))
    ALTER TABLE dbo.signos_vitales WITH CHECK ADD CONSTRAINT CK_signos_vitales_talla CHECK (talla>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_signos_vitales_frecuencia_cardiaca'' AND parent_object_id=OBJECT_ID(N''dbo.signos_vitales''))
    ALTER TABLE dbo.signos_vitales WITH CHECK ADD CONSTRAINT CK_signos_vitales_frecuencia_cardiaca CHECK (frecuencia_cardiaca>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_signos_vitales_frecuencia_respiratoria'' AND parent_object_id=OBJECT_ID(N''dbo.signos_vitales''))
    ALTER TABLE dbo.signos_vitales WITH CHECK ADD CONSTRAINT CK_signos_vitales_frecuencia_respiratoria CHECK (frecuencia_respiratoria>=0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_pagos_monto_positivo'' AND parent_object_id=OBJECT_ID(N''dbo.pagos''))
    ALTER TABLE dbo.pagos WITH CHECK ADD CONSTRAINT CK_pagos_monto_positivo CHECK (monto>0);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_recetas_medicas_vigencia'' AND parent_object_id=OBJECT_ID(N''dbo.recetas_medicas''))
    ALTER TABLE dbo.recetas_medicas WITH CHECK ADD CONSTRAINT CK_recetas_medicas_vigencia CHECK (vigente_hasta IS NULL OR vigente_hasta>=CONVERT(DATE,fecha_emision));';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_camas_estatus'' AND parent_object_id=OBJECT_ID(N''dbo.camas''))
    ALTER TABLE dbo.camas WITH CHECK ADD CONSTRAINT CK_camas_estatus CHECK (estatus_cama IN (''disponible'',''ocupada'',''mantenimiento''));';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name=N''CK_bitacora_auditoria_accion'' AND parent_object_id=OBJECT_ID(N''dbo.bitacora_auditoria''))
    ALTER TABLE dbo.bitacora_auditoria WITH CHECK ADD CONSTRAINT CK_bitacora_auditoria_accion CHECK (accion IN (''INSERT'',''UPDATE'',''DELETE'',''BAJA_LOGICA'',''REACTIVACION''));';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.roles_permisos'') AND ic.key_ordinal=1 AND c.name=N''rol_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_roles_permisos_rol_id ON dbo.roles_permisos(rol_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.roles_permisos'') AND ic.key_ordinal=1 AND c.name=N''permiso_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_roles_permisos_permiso_id ON dbo.roles_permisos(permiso_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.bitacora_auditoria'') AND ic.key_ordinal=1 AND c.name=N''usuario_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_bitacora_auditoria_usuario_id ON dbo.bitacora_auditoria(usuario_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.estados'') AND ic.key_ordinal=1 AND c.name=N''pais_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_estados_pais_id ON dbo.estados(pais_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.ciudades'') AND ic.key_ordinal=1 AND c.name=N''estado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_ciudades_estado_id ON dbo.ciudades(estado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.codigos_postales'') AND ic.key_ordinal=1 AND c.name=N''ciudad_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_codigos_postales_ciudad_id ON dbo.codigos_postales(ciudad_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.hospitales'') AND ic.key_ordinal=1 AND c.name=N''ciudad_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_hospitales_ciudad_id ON dbo.hospitales(ciudad_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.hospitales'') AND ic.key_ordinal=1 AND c.name=N''codigo_postal_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_hospitales_codigo_postal_id ON dbo.hospitales(codigo_postal_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.edificios'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_edificios_hospital_id ON dbo.edificios(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pisos'') AND ic.key_ordinal=1 AND c.name=N''edificio_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pisos_edificio_id ON dbo.pisos(edificio_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.areas'') AND ic.key_ordinal=1 AND c.name=N''piso_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_areas_piso_id ON dbo.areas(piso_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consultorios'') AND ic.key_ordinal=1 AND c.name=N''area_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consultorios_area_id ON dbo.consultorios(area_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.quirofanos'') AND ic.key_ordinal=1 AND c.name=N''area_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_quirofanos_area_id ON dbo.quirofanos(area_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.habitaciones'') AND ic.key_ordinal=1 AND c.name=N''area_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_habitaciones_area_id ON dbo.habitaciones(area_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.camas'') AND ic.key_ordinal=1 AND c.name=N''habitacion_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_camas_habitacion_id ON dbo.camas(habitacion_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.almacenes'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_almacenes_hospital_id ON dbo.almacenes(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.departamentos_rh'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_departamentos_rh_hospital_id ON dbo.departamentos_rh(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.empleados'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_empleados_hospital_id ON dbo.empleados(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.empleados'') AND ic.key_ordinal=1 AND c.name=N''departamento_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_empleados_departamento_id ON dbo.empleados(departamento_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.empleados'') AND ic.key_ordinal=1 AND c.name=N''puesto_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_empleados_puesto_id ON dbo.empleados(puesto_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.empleados'') AND ic.key_ordinal=1 AND c.name=N''genero_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_empleados_genero_id ON dbo.empleados(genero_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.doctores'') AND ic.key_ordinal=1 AND c.name=N''empleado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_doctores_empleado_id ON dbo.doctores(empleado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.doctores_especialidades'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_doctores_especialidades_doctor_id ON dbo.doctores_especialidades(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.doctores_especialidades'') AND ic.key_ordinal=1 AND c.name=N''especialidad_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_doctores_especialidades_especialidad_id ON dbo.doctores_especialidades(especialidad_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cedulas_profesionales'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cedulas_profesionales_doctor_id ON dbo.cedulas_profesionales(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.turnos'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_turnos_hospital_id ON dbo.turnos(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.horarios_empleados'') AND ic.key_ordinal=1 AND c.name=N''empleado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_horarios_empleados_empleado_id ON dbo.horarios_empleados(empleado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.horarios_empleados'') AND ic.key_ordinal=1 AND c.name=N''turno_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_horarios_empleados_turno_id ON dbo.horarios_empleados(turno_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.contratos_laborales'') AND ic.key_ordinal=1 AND c.name=N''empleado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_contratos_laborales_empleado_id ON dbo.contratos_laborales(empleado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.contratos_laborales'') AND ic.key_ordinal=1 AND c.name=N''tipo_contrato_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_contratos_laborales_tipo_contrato_id ON dbo.contratos_laborales(tipo_contrato_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.contratos_laborales'') AND ic.key_ordinal=1 AND c.name=N''moneda_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_contratos_laborales_moneda_id ON dbo.contratos_laborales(moneda_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.nominas'') AND ic.key_ordinal=1 AND c.name=N''empleado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_nominas_empleado_id ON dbo.nominas(empleado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.asistencias'') AND ic.key_ordinal=1 AND c.name=N''empleado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_asistencias_empleado_id ON dbo.asistencias(empleado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.vacaciones_permisos'') AND ic.key_ordinal=1 AND c.name=N''empleado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_vacaciones_permisos_empleado_id ON dbo.vacaciones_permisos(empleado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.capacitaciones'') AND ic.key_ordinal=1 AND c.name=N''empleado_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_capacitaciones_empleado_id ON dbo.capacitaciones(empleado_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes'') AND ic.key_ordinal=1 AND c.name=N''genero_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_genero_id ON dbo.pacientes(genero_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes'') AND ic.key_ordinal=1 AND c.name=N''tipo_sangre_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_tipo_sangre_id ON dbo.pacientes(tipo_sangre_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes'') AND ic.key_ordinal=1 AND c.name=N''estado_civil_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_estado_civil_id ON dbo.pacientes(estado_civil_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes'') AND ic.key_ordinal=1 AND c.name=N''ciudad_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_ciudad_id ON dbo.pacientes(ciudad_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes'') AND ic.key_ordinal=1 AND c.name=N''pais_nacionalidad_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_pais_nacionalidad_id ON dbo.pacientes(pais_nacionalidad_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.contactos_emergencia'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_contactos_emergencia_paciente_id ON dbo.contactos_emergencia(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes_alergias'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_alergias_paciente_id ON dbo.pacientes_alergias(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes_alergias'') AND ic.key_ordinal=1 AND c.name=N''alergia_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_alergias_alergia_id ON dbo.pacientes_alergias(alergia_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.antecedentes_medicos_familiares'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_antecedentes_medicos_familiares_paciente_id ON dbo.antecedentes_medicos_familiares(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.polizas_seguro'') AND ic.key_ordinal=1 AND c.name=N''aseguradora_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_polizas_seguro_aseguradora_id ON dbo.polizas_seguro(aseguradora_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes_seguros'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_seguros_paciente_id ON dbo.pacientes_seguros(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes_seguros'') AND ic.key_ordinal=1 AND c.name=N''poliza_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_seguros_poliza_id ON dbo.pacientes_seguros(poliza_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes_discapacidades'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_discapacidades_paciente_id ON dbo.pacientes_discapacidades(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pacientes_discapacidades'') AND ic.key_ordinal=1 AND c.name=N''discapacidad_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pacientes_discapacidades_discapacidad_id ON dbo.pacientes_discapacidades(discapacidad_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.tutores_responsables'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_tutores_responsables_paciente_id ON dbo.tutores_responsables(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.citas'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_citas_hospital_id ON dbo.citas(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.citas'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_citas_paciente_id ON dbo.citas(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.citas'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_citas_doctor_id ON dbo.citas(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.citas'') AND ic.key_ordinal=1 AND c.name=N''consultorio_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_citas_consultorio_id ON dbo.citas(consultorio_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.citas'') AND ic.key_ordinal=1 AND c.name=N''tipo_cita_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_citas_tipo_cita_id ON dbo.citas(tipo_cita_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.citas'') AND ic.key_ordinal=1 AND c.name=N''estatus_cita_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_citas_estatus_cita_id ON dbo.citas(estatus_cita_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consultas'') AND ic.key_ordinal=1 AND c.name=N''cita_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consultas_cita_id ON dbo.consultas(cita_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consultas'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consultas_paciente_id ON dbo.consultas(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consultas'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consultas_doctor_id ON dbo.consultas(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consultas'') AND ic.key_ordinal=1 AND c.name=N''consultorio_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consultas_consultorio_id ON dbo.consultas(consultorio_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consultas'') AND ic.key_ordinal=1 AND c.name=N''motivo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consultas_motivo_id ON dbo.consultas(motivo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.diagnosticos'') AND ic.key_ordinal=1 AND c.name=N''consulta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_diagnosticos_consulta_id ON dbo.diagnosticos(consulta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.diagnosticos'') AND ic.key_ordinal=1 AND c.name=N''cie10_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_diagnosticos_cie10_id ON dbo.diagnosticos(cie10_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.signos_vitales'') AND ic.key_ordinal=1 AND c.name=N''consulta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_signos_vitales_consulta_id ON dbo.signos_vitales(consulta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.notas_medicas'') AND ic.key_ordinal=1 AND c.name=N''consulta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_notas_medicas_consulta_id ON dbo.notas_medicas(consulta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.notas_medicas'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_notas_medicas_paciente_id ON dbo.notas_medicas(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.notas_medicas'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_notas_medicas_doctor_id ON dbo.notas_medicas(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.expedientes_clinicos'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_expedientes_clinicos_paciente_id ON dbo.expedientes_clinicos(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.expedientes_clinicos'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_expedientes_clinicos_hospital_id ON dbo.expedientes_clinicos(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.admisiones'') AND ic.key_ordinal=1 AND c.name=N''expediente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_admisiones_expediente_id ON dbo.admisiones(expediente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.admisiones'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_admisiones_hospital_id ON dbo.admisiones(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.admisiones'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_admisiones_paciente_id ON dbo.admisiones(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.admisiones'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_admisiones_doctor_id ON dbo.admisiones(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.altas_medicas'') AND ic.key_ordinal=1 AND c.name=N''admision_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_altas_medicas_admision_id ON dbo.altas_medicas(admision_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.altas_medicas'') AND ic.key_ordinal=1 AND c.name=N''tipo_alta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_altas_medicas_tipo_alta_id ON dbo.altas_medicas(tipo_alta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.altas_medicas'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_altas_medicas_doctor_id ON dbo.altas_medicas(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.hospitalizaciones'') AND ic.key_ordinal=1 AND c.name=N''admision_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_hospitalizaciones_admision_id ON dbo.hospitalizaciones(admision_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.hospitalizaciones'') AND ic.key_ordinal=1 AND c.name=N''cama_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_hospitalizaciones_cama_id ON dbo.hospitalizaciones(cama_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.hospitalizaciones'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_hospitalizaciones_doctor_id ON dbo.hospitalizaciones(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cirugias'') AND ic.key_ordinal=1 AND c.name=N''hospitalizacion_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cirugias_hospitalizacion_id ON dbo.cirugias(hospitalizacion_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cirugias'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cirugias_paciente_id ON dbo.cirugias(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cirugias'') AND ic.key_ordinal=1 AND c.name=N''quirofano_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cirugias_quirofano_id ON dbo.cirugias(quirofano_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cirugias'') AND ic.key_ordinal=1 AND c.name=N''tipo_cirugia_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cirugias_tipo_cirugia_id ON dbo.cirugias(tipo_cirugia_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cirugias'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cirugias_doctor_id ON dbo.cirugias(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.procedimientos_medicos'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_procedimientos_medicos_paciente_id ON dbo.procedimientos_medicos(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.procedimientos_medicos'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_procedimientos_medicos_doctor_id ON dbo.procedimientos_medicos(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.procedimientos_medicos'') AND ic.key_ordinal=1 AND c.name=N''consulta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_procedimientos_medicos_consulta_id ON dbo.procedimientos_medicos(consulta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consentimientos_informados'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consentimientos_informados_paciente_id ON dbo.consentimientos_informados(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consentimientos_informados'') AND ic.key_ordinal=1 AND c.name=N''cirugia_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consentimientos_informados_cirugia_id ON dbo.consentimientos_informados(cirugia_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.consentimientos_informados'') AND ic.key_ordinal=1 AND c.name=N''procedimiento_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_consentimientos_informados_procedimiento_id ON dbo.consentimientos_informados(procedimiento_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.evolucion_pacientes'') AND ic.key_ordinal=1 AND c.name=N''hospitalizacion_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_evolucion_pacientes_hospitalizacion_id ON dbo.evolucion_pacientes(hospitalizacion_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.evolucion_pacientes'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_evolucion_pacientes_doctor_id ON dbo.evolucion_pacientes(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.tipos_estudio_laboratorio'') AND ic.key_ordinal=1 AND c.name=N''unidad_medida_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_tipos_estudio_laboratorio_unidad_medida_id ON dbo.tipos_estudio_laboratorio(unidad_medida_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.estudios_laboratorio'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_estudios_laboratorio_paciente_id ON dbo.estudios_laboratorio(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.estudios_laboratorio'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_estudios_laboratorio_doctor_id ON dbo.estudios_laboratorio(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.estudios_laboratorio'') AND ic.key_ordinal=1 AND c.name=N''tipo_estudio_lab_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_estudios_laboratorio_tipo_estudio_lab_id ON dbo.estudios_laboratorio(tipo_estudio_lab_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.resultados_laboratorio'') AND ic.key_ordinal=1 AND c.name=N''estudio_lab_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_resultados_laboratorio_estudio_lab_id ON dbo.resultados_laboratorio(estudio_lab_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.resultados_laboratorio'') AND ic.key_ordinal=1 AND c.name=N''unidad_medida_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_resultados_laboratorio_unidad_medida_id ON dbo.resultados_laboratorio(unidad_medida_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.resultados_laboratorio'') AND ic.key_ordinal=1 AND c.name=N''validado_por_doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_resultados_laboratorio_validado_por_doctor_id ON dbo.resultados_laboratorio(validado_por_doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.estudios_imagenologia'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_estudios_imagenologia_paciente_id ON dbo.estudios_imagenologia(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.estudios_imagenologia'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_estudios_imagenologia_doctor_id ON dbo.estudios_imagenologia(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.estudios_imagenologia'') AND ic.key_ordinal=1 AND c.name=N''tipo_estudio_img_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_estudios_imagenologia_tipo_estudio_img_id ON dbo.estudios_imagenologia(tipo_estudio_img_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.resultados_imagenologia'') AND ic.key_ordinal=1 AND c.name=N''estudio_img_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_resultados_imagenologia_estudio_img_id ON dbo.resultados_imagenologia(estudio_img_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.resultados_imagenologia'') AND ic.key_ordinal=1 AND c.name=N''radiologo_doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_resultados_imagenologia_radiologo_doctor_id ON dbo.resultados_imagenologia(radiologo_doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.ordenes_medicas'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_ordenes_medicas_paciente_id ON dbo.ordenes_medicas(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.ordenes_medicas'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_ordenes_medicas_doctor_id ON dbo.ordenes_medicas(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.ordenes_medicas'') AND ic.key_ordinal=1 AND c.name=N''consulta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_ordenes_medicas_consulta_id ON dbo.ordenes_medicas(consulta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_ordenes_medicas'') AND ic.key_ordinal=1 AND c.name=N''orden_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_ordenes_medicas_orden_id ON dbo.detalle_ordenes_medicas(orden_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.laboratorios_farmaceuticos'') AND ic.key_ordinal=1 AND c.name=N''pais_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_laboratorios_farmaceuticos_pais_id ON dbo.laboratorios_farmaceuticos(pais_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.medicamentos'') AND ic.key_ordinal=1 AND c.name=N''categoria_medicamento_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_medicamentos_categoria_medicamento_id ON dbo.medicamentos(categoria_medicamento_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.medicamentos'') AND ic.key_ordinal=1 AND c.name=N''laboratorio_farmaceutico_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_medicamentos_laboratorio_farmaceutico_id ON dbo.medicamentos(laboratorio_farmaceutico_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.presentaciones_medicamentos'') AND ic.key_ordinal=1 AND c.name=N''medicamento_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_presentaciones_medicamentos_medicamento_id ON dbo.presentaciones_medicamentos(medicamento_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.presentaciones_medicamentos'') AND ic.key_ordinal=1 AND c.name=N''unidad_medida_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_presentaciones_medicamentos_unidad_medida_id ON dbo.presentaciones_medicamentos(unidad_medida_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.interacciones_medicamentos'') AND ic.key_ordinal=1 AND c.name=N''medicamento_id_1'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_interacciones_medicamentos_medicamento_id_1 ON dbo.interacciones_medicamentos(medicamento_id_1);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.interacciones_medicamentos'') AND ic.key_ordinal=1 AND c.name=N''medicamento_id_2'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_interacciones_medicamentos_medicamento_id_2 ON dbo.interacciones_medicamentos(medicamento_id_2);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.recetas_medicas'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_recetas_medicas_paciente_id ON dbo.recetas_medicas(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.recetas_medicas'') AND ic.key_ordinal=1 AND c.name=N''doctor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_recetas_medicas_doctor_id ON dbo.recetas_medicas(doctor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.recetas_medicas'') AND ic.key_ordinal=1 AND c.name=N''consulta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_recetas_medicas_consulta_id ON dbo.recetas_medicas(consulta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_recetas'') AND ic.key_ordinal=1 AND c.name=N''receta_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_recetas_receta_id ON dbo.detalle_recetas(receta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_recetas'') AND ic.key_ordinal=1 AND c.name=N''presentacion_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_recetas_presentacion_id ON dbo.detalle_recetas(presentacion_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.lotes_medicamentos'') AND ic.key_ordinal=1 AND c.name=N''presentacion_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_lotes_medicamentos_presentacion_id ON dbo.lotes_medicamentos(presentacion_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.lotes_medicamentos'') AND ic.key_ordinal=1 AND c.name=N''proveedor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_lotes_medicamentos_proveedor_id ON dbo.lotes_medicamentos(proveedor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.inventario_farmacia'') AND ic.key_ordinal=1 AND c.name=N''almacen_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_inventario_farmacia_almacen_id ON dbo.inventario_farmacia(almacen_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.inventario_farmacia'') AND ic.key_ordinal=1 AND c.name=N''lote_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_inventario_farmacia_lote_id ON dbo.inventario_farmacia(lote_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.movimientos_inventario_farmacia'') AND ic.key_ordinal=1 AND c.name=N''inventario_farmacia_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_movimientos_inventario_farmacia_inventario_farmacia_id ON dbo.movimientos_inventario_farmacia(inventario_farmacia_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.movimientos_inventario_farmacia'') AND ic.key_ordinal=1 AND c.name=N''tipo_movimiento_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_movimientos_inventario_farmacia_tipo_movimiento_id ON dbo.movimientos_inventario_farmacia(tipo_movimiento_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.devoluciones_farmacia'') AND ic.key_ordinal=1 AND c.name=N''lote_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_devoluciones_farmacia_lote_id ON dbo.devoluciones_farmacia(lote_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.devoluciones_farmacia'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_devoluciones_farmacia_paciente_id ON dbo.devoluciones_farmacia(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.compras_farmacia'') AND ic.key_ordinal=1 AND c.name=N''proveedor_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_compras_farmacia_proveedor_id ON dbo.compras_farmacia(proveedor_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.compras_farmacia'') AND ic.key_ordinal=1 AND c.name=N''almacen_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_compras_farmacia_almacen_id ON dbo.compras_farmacia(almacen_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_compras_farmacia'') AND ic.key_ordinal=1 AND c.name=N''compra_farmacia_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_compras_farmacia_compra_farmacia_id ON dbo.detalle_compras_farmacia(compra_farmacia_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_compras_farmacia'') AND ic.key_ordinal=1 AND c.name=N''presentacion_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_compras_farmacia_presentacion_id ON dbo.detalle_compras_farmacia(presentacion_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.fabricantes_insumos'') AND ic.key_ordinal=1 AND c.name=N''pais_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_fabricantes_insumos_pais_id ON dbo.fabricantes_insumos(pais_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.insumos_medicos'') AND ic.key_ordinal=1 AND c.name=N''categoria_insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_insumos_medicos_categoria_insumo_id ON dbo.insumos_medicos(categoria_insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.insumos_medicos'') AND ic.key_ordinal=1 AND c.name=N''fabricante_insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_insumos_medicos_fabricante_insumo_id ON dbo.insumos_medicos(fabricante_insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.insumos_medicos'') AND ic.key_ordinal=1 AND c.name=N''unidad_medida_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_insumos_medicos_unidad_medida_id ON dbo.insumos_medicos(unidad_medida_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.lotes_insumos'') AND ic.key_ordinal=1 AND c.name=N''insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_lotes_insumos_insumo_id ON dbo.lotes_insumos(insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.lotes_insumos'') AND ic.key_ordinal=1 AND c.name=N''proveedor_insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_lotes_insumos_proveedor_insumo_id ON dbo.lotes_insumos(proveedor_insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.inventario_insumos'') AND ic.key_ordinal=1 AND c.name=N''almacen_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_inventario_insumos_almacen_id ON dbo.inventario_insumos(almacen_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.inventario_insumos'') AND ic.key_ordinal=1 AND c.name=N''lote_insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_inventario_insumos_lote_insumo_id ON dbo.inventario_insumos(lote_insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.movimientos_inventario_insumos'') AND ic.key_ordinal=1 AND c.name=N''inventario_insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_movimientos_inventario_insumos_inventario_insumo_id ON dbo.movimientos_inventario_insumos(inventario_insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.movimientos_inventario_insumos'') AND ic.key_ordinal=1 AND c.name=N''tipo_movimiento_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_movimientos_inventario_insumos_tipo_movimiento_id ON dbo.movimientos_inventario_insumos(tipo_movimiento_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.compras_insumos'') AND ic.key_ordinal=1 AND c.name=N''proveedor_insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_compras_insumos_proveedor_insumo_id ON dbo.compras_insumos(proveedor_insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.compras_insumos'') AND ic.key_ordinal=1 AND c.name=N''almacen_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_compras_insumos_almacen_id ON dbo.compras_insumos(almacen_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_compras_insumos'') AND ic.key_ordinal=1 AND c.name=N''compra_insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_compras_insumos_compra_insumo_id ON dbo.detalle_compras_insumos(compra_insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_compras_insumos'') AND ic.key_ordinal=1 AND c.name=N''insumo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_compras_insumos_insumo_id ON dbo.detalle_compras_insumos(insumo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.equipos_medicos'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_equipos_medicos_hospital_id ON dbo.equipos_medicos(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.equipos_medicos'') AND ic.key_ordinal=1 AND c.name=N''area_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_equipos_medicos_area_id ON dbo.equipos_medicos(area_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.mantenimientos_equipos'') AND ic.key_ordinal=1 AND c.name=N''equipo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_mantenimientos_equipos_equipo_id ON dbo.mantenimientos_equipos(equipo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.servicios_hospitalarios'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_servicios_hospitalarios_hospital_id ON dbo.servicios_hospitalarios(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.precios_servicios'') AND ic.key_ordinal=1 AND c.name=N''servicio_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_precios_servicios_servicio_id ON dbo.precios_servicios(servicio_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.precios_servicios'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_precios_servicios_hospital_id ON dbo.precios_servicios(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.precios_servicios'') AND ic.key_ordinal=1 AND c.name=N''moneda_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_precios_servicios_moneda_id ON dbo.precios_servicios(moneda_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.convenios_empresariales'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_convenios_empresariales_hospital_id ON dbo.convenios_empresariales(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cuentas_pacientes'') AND ic.key_ordinal=1 AND c.name=N''paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cuentas_pacientes_paciente_id ON dbo.cuentas_pacientes(paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cuentas_pacientes'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cuentas_pacientes_hospital_id ON dbo.cuentas_pacientes(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cuentas_pacientes'') AND ic.key_ordinal=1 AND c.name=N''admision_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cuentas_pacientes_admision_id ON dbo.cuentas_pacientes(admision_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cargos_cuenta_paciente'') AND ic.key_ordinal=1 AND c.name=N''cuenta_paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cargos_cuenta_paciente_cuenta_paciente_id ON dbo.cargos_cuenta_paciente(cuenta_paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.cargos_cuenta_paciente'') AND ic.key_ordinal=1 AND c.name=N''servicio_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_cargos_cuenta_paciente_servicio_id ON dbo.cargos_cuenta_paciente(servicio_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.facturas'') AND ic.key_ordinal=1 AND c.name=N''cuenta_paciente_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_facturas_cuenta_paciente_id ON dbo.facturas(cuenta_paciente_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.facturas'') AND ic.key_ordinal=1 AND c.name=N''hospital_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_facturas_hospital_id ON dbo.facturas(hospital_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_facturas'') AND ic.key_ordinal=1 AND c.name=N''factura_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_facturas_factura_id ON dbo.detalle_facturas(factura_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.detalle_facturas'') AND ic.key_ordinal=1 AND c.name=N''cargo_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_detalle_facturas_cargo_id ON dbo.detalle_facturas(cargo_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pagos'') AND ic.key_ordinal=1 AND c.name=N''factura_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pagos_factura_id ON dbo.pagos(factura_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.index_columns AS ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id JOIN sys.columns AS c ON c.object_id=ic.object_id AND c.column_id=ic.column_id WHERE i.object_id=OBJECT_ID(N''dbo.pagos'') AND ic.key_ordinal=1 AND c.name=N''metodo_pago_id'' AND i.is_disabled=0 AND i.has_filter=0)
    CREATE INDEX IX_pagos_metodo_pago_id ON dbo.pagos(metodo_pago_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.detalle_ordenes_medicas'') AND name=N''IX_detalle_orden_estudio_lab_id'') CREATE INDEX IX_detalle_orden_estudio_lab_id ON dbo.detalle_ordenes_medicas(estudio_lab_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.detalle_ordenes_medicas'') AND name=N''IX_detalle_orden_estudio_img_id'') CREATE INDEX IX_detalle_orden_estudio_img_id ON dbo.detalle_ordenes_medicas(estudio_img_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.detalle_ordenes_medicas'') AND name=N''IX_detalle_orden_receta_id'') CREATE INDEX IX_detalle_orden_receta_id ON dbo.detalle_ordenes_medicas(receta_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.detalle_ordenes_medicas'') AND name=N''IX_detalle_orden_procedimiento_id'') CREATE INDEX IX_detalle_orden_procedimiento_id ON dbo.detalle_ordenes_medicas(procedimiento_id);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.citas'') AND name=N''IX_citas_agenda_doctor'') CREATE INDEX IX_citas_agenda_doctor ON dbo.citas(doctor_id,fecha_hora);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.citas'') AND name=N''IX_citas_agenda_consultorio'') CREATE INDEX IX_citas_agenda_consultorio ON dbo.citas(consultorio_id,fecha_hora);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.consultas'') AND name=N''IX_consultas_historial_paciente'') CREATE INDEX IX_consultas_historial_paciente ON dbo.consultas(paciente_id,fecha_hora);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.hospitalizaciones'') AND name=N''IX_hospitalizaciones_ocupacion_cama'') CREATE INDEX IX_hospitalizaciones_ocupacion_cama ON dbo.hospitalizaciones(cama_id,fecha_ingreso);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.movimientos_inventario_farmacia'') AND name=N''IX_movimientos_inventario_farmacia_historial'') CREATE INDEX IX_movimientos_inventario_farmacia_historial ON dbo.movimientos_inventario_farmacia(inventario_farmacia_id,fecha_movimiento);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.movimientos_inventario_insumos'') AND name=N''IX_movimientos_inventario_insumos_historial'') CREATE INDEX IX_movimientos_inventario_insumos_historial ON dbo.movimientos_inventario_insumos(inventario_insumo_id,fecha_movimiento);';
    EXEC sys.sp_executesql N'IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID(N''dbo.bitacora_auditoria'') AND name=N''IX_bitacora_auditoria_registro_fecha'') CREATE INDEX IX_bitacora_auditoria_registro_fecha ON dbo.bitacora_auditoria(tabla_afectada,registro_id,fecha_accion);';
    EXEC sys.sp_executesql N'CREATE OR ALTER VIEW dbo.v_areas_hospital
AS SELECT a.area_id,e.hospital_id FROM dbo.areas AS a
JOIN dbo.pisos AS p ON p.piso_id=a.piso_id
JOIN dbo.edificios AS e ON e.edificio_id=p.edificio_id;';
    EXEC sys.sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_recalcular_saldos
    @cuentas NVARCHAR(MAX)=NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE c WITH (UPDLOCK) SET saldo_actual=v.nuevo
    FROM dbo.cuentas_pacientes AS c
    OUTER APPLY (SELECT SUM(x.subtotal) AS monto FROM dbo.cargos_cuenta_paciente AS x WITH (HOLDLOCK) WHERE x.cuenta_paciente_id=c.cuenta_paciente_id AND x.activo=1) AS ca
    OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_facturas AS d WITH (HOLDLOCK) JOIN dbo.facturas AS f WITH (HOLDLOCK) ON f.factura_id=d.factura_id WHERE f.cuenta_paciente_id=c.cuenta_paciente_id AND d.activo=1 AND d.cargo_id IS NULL AND f.activo=1 AND LOWER(LTRIM(RTRIM(f.estatus))) NOT IN (''cancelada'',''cancelado'')) AS li
    OUTER APPLY (SELECT SUM(f.impuestos) AS monto FROM dbo.facturas AS f WITH (HOLDLOCK) WHERE f.cuenta_paciente_id=c.cuenta_paciente_id AND f.activo=1 AND LOWER(LTRIM(RTRIM(f.estatus))) NOT IN (''cancelada'',''cancelado'')) AS im
    OUTER APPLY (SELECT SUM(p.monto) AS monto FROM dbo.pagos AS p WITH (HOLDLOCK) JOIN dbo.facturas AS f WITH (HOLDLOCK) ON f.factura_id=p.factura_id WHERE f.cuenta_paciente_id=c.cuenta_paciente_id AND p.activo=1 AND f.activo=1 AND LOWER(LTRIM(RTRIM(f.estatus))) NOT IN (''cancelada'',''cancelado'')) AS pa
    CROSS APPLY (SELECT COALESCE(ca.monto,0)+COALESCE(li.monto,0)+COALESCE(im.monto,0)-COALESCE(pa.monto,0) AS nuevo) AS v
    WHERE c.saldo_actual<>v.nuevo AND (@cuentas IS NULL OR c.cuenta_paciente_id IN (SELECT TRY_CONVERT(INT,[value]) FROM OPENJSON(@cuentas)));
END;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.hospitales AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.codigos_postales AS p WITH (UPDLOCK,HOLDLOCK) ON p.codigo_postal_id=h.codigo_postal_id WHERE h.ciudad_id IS NOT NULL AND h.ciudad_id<>p.ciudad_id) THROW 51100, N''La ciudad del hospital debe coincidir con su codigo postal.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.empleados AS e WITH (UPDLOCK,HOLDLOCK) JOIN dbo.departamentos_rh AS d WITH (UPDLOCK,HOLDLOCK) ON d.departamento_id=e.departamento_id WHERE e.hospital_id<>d.hospital_id) THROW 51101, N''El departamento debe pertenecer al hospital del empleado.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.horarios_empleados AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.empleados AS e WITH (UPDLOCK,HOLDLOCK) ON e.empleado_id=h.empleado_id JOIN dbo.turnos AS t WITH (UPDLOCK,HOLDLOCK) ON t.turno_id=h.turno_id WHERE e.hospital_id<>t.hospital_id) THROW 51102, N''El turno debe pertenecer al hospital del empleado.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.citas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultorios AS s WITH (UPDLOCK,HOLDLOCK) ON s.consultorio_id=c.consultorio_id JOIN dbo.v_areas_hospital AS a WITH (UPDLOCK,HOLDLOCK) ON a.area_id=s.area_id WHERE c.hospital_id<>a.hospital_id) THROW 51103, N''El consultorio debe pertenecer al hospital de la cita.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.citas AS a WITH (UPDLOCK,HOLDLOCK) ON a.cita_id=c.cita_id WHERE c.paciente_id<>a.paciente_id OR c.doctor_id<>a.doctor_id OR ISNULL(c.consultorio_id,-1)<>ISNULL(a.consultorio_id,-1)) THROW 51104, N''La consulta debe coincidir con el paciente, doctor y consultorio de su cita.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.notas_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE d.paciente_id<>c.paciente_id) THROW 51105, N''El paciente de notas_medicas debe coincidir con el de la consulta.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.procedimientos_medicos AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE d.paciente_id<>c.paciente_id) THROW 51106, N''El paciente de procedimientos_medicos debe coincidir con el de la consulta.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.recetas_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE d.paciente_id<>c.paciente_id) THROW 51107, N''El paciente de recetas_medicas debe coincidir con el de la consulta.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE d.paciente_id<>c.paciente_id) THROW 51108, N''El paciente de ordenes_medicas debe coincidir con el de la consulta.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) JOIN dbo.expedientes_clinicos AS e WITH (UPDLOCK,HOLDLOCK) ON e.expediente_id=a.expediente_id WHERE a.paciente_id<>e.paciente_id OR a.hospital_id<>e.hospital_id) THROW 51109, N''La admision debe coincidir con el paciente y hospital del expediente.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.altas_medicas AS a WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS d WITH (UPDLOCK,HOLDLOCK) ON d.admision_id=a.admision_id WHERE a.fecha_alta<d.fecha_admision) THROW 51110, N''El alta no puede ser anterior a la admision.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) THROW 51111, N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) THROW 51112, N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.consentimientos_informados AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cirugias AS p WITH (UPDLOCK,HOLDLOCK) ON p.cirugia_id=c.cirugia_id WHERE c.paciente_id<>p.paciente_id) THROW 51113, N''El consentimiento debe corresponder al paciente de su cirugia o procedimiento.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.consentimientos_informados AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.procedimientos_medicos AS p WITH (UPDLOCK,HOLDLOCK) ON p.procedimiento_id=c.procedimiento_id WHERE c.paciente_id<>p.paciente_id) THROW 51114, N''El consentimiento debe corresponder al paciente de su cirugia o procedimiento.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.cuentas_pacientes AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=c.admision_id WHERE c.paciente_id<>a.paciente_id OR c.hospital_id<>a.hospital_id) THROW 51115, N''La cuenta debe coincidir con el paciente y hospital de su admision.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.precios_servicios AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.servicios_hospitalarios AS s WITH (UPDLOCK,HOLDLOCK) ON s.servicio_id=p.servicio_id WHERE s.hospital_id IS NOT NULL AND p.hospital_id<>s.hospital_id) THROW 51116, N''El precio debe corresponder al hospital del servicio.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cuentas_pacientes AS p WITH (UPDLOCK,HOLDLOCK) ON p.cuenta_paciente_id=c.cuenta_paciente_id JOIN dbo.servicios_hospitalarios AS s WITH (UPDLOCK,HOLDLOCK) ON s.servicio_id=c.servicio_id WHERE s.hospital_id IS NOT NULL AND p.hospital_id<>s.hospital_id) THROW 51117, N''El cargo debe corresponder a un servicio del hospital de la cuenta.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cuentas_pacientes AS c WITH (UPDLOCK,HOLDLOCK) ON c.cuenta_paciente_id=f.cuenta_paciente_id WHERE f.hospital_id<>c.hospital_id) THROW 51118, N''La factura debe pertenecer al hospital de la cuenta.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.detalle_facturas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) ON f.factura_id=d.factura_id JOIN dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) ON c.cargo_id=d.cargo_id WHERE f.cuenta_paciente_id<>c.cuenta_paciente_id) THROW 51119, N''El cargo facturado debe pertenecer a la misma cuenta de la factura.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_laboratorio AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_lab_id=d.estudio_lab_id WHERE o.tipo_orden<>''laboratorio'' OR o.paciente_id<>r.paciente_id) THROW 51120, N''La referencia de la orden debe coincidir con su tipo y paciente.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_imagenologia AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_img_id=d.estudio_img_id WHERE o.tipo_orden<>''imagen'' OR o.paciente_id<>r.paciente_id) THROW 51121, N''La referencia de la orden debe coincidir con su tipo y paciente.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.recetas_medicas AS r WITH (UPDLOCK,HOLDLOCK) ON r.receta_id=d.receta_id WHERE o.tipo_orden<>''medicamento'' OR o.paciente_id<>r.paciente_id) THROW 51122, N''La referencia de la orden debe coincidir con su tipo y paciente.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.procedimientos_medicos AS r WITH (UPDLOCK,HOLDLOCK) ON r.procedimiento_id=d.procedimiento_id WHERE o.tipo_orden<>''procedimiento'' OR o.paciente_id<>r.paciente_id) THROW 51123, N''La referencia de la orden debe coincidir con su tipo y paciente.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.resultados_laboratorio AS r WITH (UPDLOCK,HOLDLOCK) JOIN dbo.estudios_laboratorio AS e WITH (UPDLOCK,HOLDLOCK) ON e.estudio_lab_id=r.estudio_lab_id WHERE r.fecha_resultado<e.fecha_solicitud) THROW 51124, N''Un resultado no puede ser anterior a la solicitud de su estudio.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.resultados_imagenologia AS r WITH (UPDLOCK,HOLDLOCK) JOIN dbo.estudios_imagenologia AS e WITH (UPDLOCK,HOLDLOCK) ON e.estudio_img_id=r.estudio_img_id WHERE r.fecha_resultado<e.fecha_solicitud) THROW 51125, N''Un resultado no puede ser anterior a la solicitud de su estudio.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.pagos AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.metodos_pago AS m WITH (UPDLOCK,HOLDLOCK) ON m.metodo_pago_id=p.metodo_pago_id WHERE p.activo=1 AND m.requiere_referencia=1 AND NULLIF(LTRIM(RTRIM(p.referencia_transaccion)),'''') IS NULL) THROW 51126, N''El metodo de pago requiere una referencia de transaccion.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.pagos AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) ON f.factura_id=p.factura_id WHERE p.activo=1 AND (f.activo=0 OR LOWER(LTRIM(RTRIM(f.estatus))) IN (''cancelada'',''cancelado''))) THROW 51127, N''No puede haber pagos activos en una factura cancelada o inactiva.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.citas AS a WITH (UPDLOCK,HOLDLOCK)
JOIN dbo.estatus_citas AS ea WITH (UPDLOCK,HOLDLOCK) ON ea.estatus_cita_id=a.estatus_cita_id
JOIN dbo.citas AS b WITH (UPDLOCK,HOLDLOCK) ON a.cita_id<b.cita_id
JOIN dbo.estatus_citas AS eb WITH (UPDLOCK,HOLDLOCK) ON eb.estatus_cita_id=b.estatus_cita_id
WHERE a.activo=1 AND b.activo=1 AND ea.bloquea_agenda=1 AND eb.bloquea_agenda=1
AND (a.doctor_id=b.doctor_id OR (a.consultorio_id IS NOT NULL AND a.consultorio_id=b.consultorio_id))
AND a.fecha_hora<b.fecha_hora_fin AND b.fecha_hora<a.fecha_hora_fin) THROW 51128, N''El doctor o consultorio ya tiene una cita en ese intervalo.'', 1;';
    EXEC sys.sp_executesql N'IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS a WITH (UPDLOCK,HOLDLOCK)
JOIN dbo.hospitalizaciones AS b WITH (UPDLOCK,HOLDLOCK) ON a.hospitalizacion_id<b.hospitalizacion_id AND a.cama_id=b.cama_id
WHERE a.activo=1 AND b.activo=1
AND a.fecha_ingreso<COALESCE(b.fecha_egreso,CONVERT(DATETIME2,''9999-12-31 23:59:59.9999999''))
AND b.fecha_ingreso<COALESCE(a.fecha_egreso,CONVERT(DATETIME2,''9999-12-31 23:59:59.9999999''))) THROW 51129, N''La cama ya esta asignada en ese intervalo.'', 1;';
    EXEC sys.sp_executesql N'UPDATE p WITH (UPDLOCK) SET total=COALESCE(x.monto,0)
FROM dbo.compras_farmacia AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_compras_farmacia AS d WITH (HOLDLOCK) WHERE d.compra_farmacia_id=p.compra_farmacia_id AND d.activo=1) AS x
WHERE p.total<>COALESCE(x.monto,0);';
    EXEC sys.sp_executesql N'UPDATE p WITH (UPDLOCK) SET total=COALESCE(x.monto,0)
FROM dbo.compras_insumos AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_compras_insumos AS d WITH (HOLDLOCK) WHERE d.compra_insumo_id=p.compra_insumo_id AND d.activo=1) AS x
WHERE p.total<>COALESCE(x.monto,0);';
    EXEC sys.sp_executesql N'UPDATE p WITH (UPDLOCK) SET subtotal=COALESCE(x.monto,0)
FROM dbo.facturas AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_facturas AS d WITH (HOLDLOCK) WHERE d.factura_id=p.factura_id AND d.activo=1) AS x
WHERE p.subtotal<>COALESCE(x.monto,0);';
    EXEC sys.sp_executesql N'EXEC dbo.usp_recalcular_saldos;';
    EXEC sys.sp_executesql N'UPDATE c WITH (UPDLOCK) SET estatus_cama=x.nuevo
FROM dbo.camas AS c CROSS APPLY (
SELECT CASE WHEN EXISTS(SELECT 1 FROM dbo.hospitalizaciones AS h WITH (HOLDLOCK) WHERE h.cama_id=c.cama_id AND h.activo=1 AND h.fecha_egreso IS NULL) THEN ''ocupada'' WHEN c.estatus_cama=''ocupada'' THEN ''disponible'' ELSE c.estatus_cama END AS nuevo
) AS x WHERE c.estatus_cama<>x.nuevo AND (1=1);';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_usuarios_control ON dbo.usuarios
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_usuarios_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.usuario_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.usuario_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.usuario_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.usuario_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.usuarios AS v JOIN inserted AS i ON i.usuario_id=v.usuario_id
    LEFT JOIN deleted AS d ON d.usuario_id=i.usuario_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''usuarios'',COALESCE(i.usuario_id,d.usuario_id),
        CASE WHEN i.usuario_id IS NULL THEN ''DELETE'' WHEN d.usuario_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.usuario_id IS NOT NULL THEN (SELECT d.usuario_id, d.rol_id, d.empleado_id, d.nombre_usuario, d.correo, d.ultimo_acceso, d.requiere_cambio_password, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.usuario_id, v.rol_id, v.empleado_id, v.nombre_usuario, v.correo, v.ultimo_acceso, v.requiere_cambio_password, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.usuarios AS v WHERE v.usuario_id=i.usuario_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.usuario_id=i.usuario_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_roles_control ON dbo.roles
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_roles_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.rol_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.rol_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.rol_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.rol_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.roles AS v JOIN inserted AS i ON i.rol_id=v.rol_id
    LEFT JOIN deleted AS d ON d.rol_id=i.rol_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''roles'',COALESCE(i.rol_id,d.rol_id),
        CASE WHEN i.rol_id IS NULL THEN ''DELETE'' WHEN d.rol_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.rol_id IS NOT NULL THEN (SELECT d.rol_id, d.nombre_rol, d.descripcion, d.nivel_acceso, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.rol_id, v.nombre_rol, v.descripcion, v.nivel_acceso, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.roles AS v WHERE v.rol_id=i.rol_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.rol_id=i.rol_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_permisos_control ON dbo.permisos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_permisos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.permiso_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.permiso_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.permiso_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.permiso_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.permisos AS v JOIN inserted AS i ON i.permiso_id=v.permiso_id
    LEFT JOIN deleted AS d ON d.permiso_id=i.permiso_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''permisos'',COALESCE(i.permiso_id,d.permiso_id),
        CASE WHEN i.permiso_id IS NULL THEN ''DELETE'' WHEN d.permiso_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.permiso_id IS NOT NULL THEN (SELECT d.permiso_id, d.nombre_permiso, d.modulo, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.permiso_id, v.nombre_permiso, v.modulo, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.permisos AS v WHERE v.permiso_id=i.permiso_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.permiso_id=i.permiso_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_roles_permisos_control ON dbo.roles_permisos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_roles_permisos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.roles_permisos_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.roles_permisos_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.roles_permisos_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.roles_permisos_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.roles_permisos AS v JOIN inserted AS i ON i.roles_permisos_id=v.roles_permisos_id
    LEFT JOIN deleted AS d ON d.roles_permisos_id=i.roles_permisos_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''roles_permisos'',COALESCE(i.roles_permisos_id,d.roles_permisos_id),
        CASE WHEN i.roles_permisos_id IS NULL THEN ''DELETE'' WHEN d.roles_permisos_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.roles_permisos_id IS NOT NULL THEN (SELECT d.roles_permisos_id, d.rol_id, d.permiso_id, d.fecha_asignacion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.roles_permisos_id, v.rol_id, v.permiso_id, v.fecha_asignacion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.roles_permisos AS v WHERE v.roles_permisos_id=i.roles_permisos_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.roles_permisos_id=i.roles_permisos_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_paises_control ON dbo.paises
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_paises_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.pais_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.pais_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.pais_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.pais_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.paises AS v JOIN inserted AS i ON i.pais_id=v.pais_id
    LEFT JOIN deleted AS d ON d.pais_id=i.pais_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''paises'',COALESCE(i.pais_id,d.pais_id),
        CASE WHEN i.pais_id IS NULL THEN ''DELETE'' WHEN d.pais_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.pais_id IS NOT NULL THEN (SELECT d.pais_id, d.nombre_pais, d.nacionalidad, d.codigo_iso, d.codigo_telefono, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.pais_id, v.nombre_pais, v.nacionalidad, v.codigo_iso, v.codigo_telefono, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.paises AS v WHERE v.pais_id=i.pais_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.pais_id=i.pais_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_estados_control ON dbo.estados
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_estados_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.estado_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.estado_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.estado_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.estado_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.estados AS v JOIN inserted AS i ON i.estado_id=v.estado_id
    LEFT JOIN deleted AS d ON d.estado_id=i.estado_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''estados'',COALESCE(i.estado_id,d.estado_id),
        CASE WHEN i.estado_id IS NULL THEN ''DELETE'' WHEN d.estado_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.estado_id IS NOT NULL THEN (SELECT d.estado_id, d.pais_id, d.nombre_estado, d.codigo_estado, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.estado_id, v.pais_id, v.nombre_estado, v.codigo_estado, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.estados AS v WHERE v.estado_id=i.estado_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.estado_id=i.estado_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_ciudades_control ON dbo.ciudades
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_ciudades_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.ciudad_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.ciudad_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.ciudad_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.ciudad_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.ciudades AS v JOIN inserted AS i ON i.ciudad_id=v.ciudad_id
    LEFT JOIN deleted AS d ON d.ciudad_id=i.ciudad_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''ciudades'',COALESCE(i.ciudad_id,d.ciudad_id),
        CASE WHEN i.ciudad_id IS NULL THEN ''DELETE'' WHEN d.ciudad_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.ciudad_id IS NOT NULL THEN (SELECT d.ciudad_id, d.estado_id, d.nombre_ciudad, d.codigo_ciudad, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.ciudad_id, v.estado_id, v.nombre_ciudad, v.codigo_ciudad, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.ciudades AS v WHERE v.ciudad_id=i.ciudad_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.ciudad_id=i.ciudad_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_codigos_postales_control ON dbo.codigos_postales
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_codigos_postales_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.hospitales AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.codigos_postales AS p WITH (UPDLOCK,HOLDLOCK) ON p.codigo_postal_id=h.codigo_postal_id WHERE (h.ciudad_id IS NOT NULL AND h.ciudad_id<>p.ciudad_id) AND (p.codigo_postal_id IN (SELECT codigo_postal_id FROM inserted UNION SELECT codigo_postal_id FROM deleted))) THROW 51100,N''La ciudad del hospital debe coincidir con su codigo postal.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.codigo_postal_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.codigo_postal_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.codigo_postal_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.codigo_postal_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.codigos_postales AS v JOIN inserted AS i ON i.codigo_postal_id=v.codigo_postal_id
    LEFT JOIN deleted AS d ON d.codigo_postal_id=i.codigo_postal_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''codigos_postales'',COALESCE(i.codigo_postal_id,d.codigo_postal_id),
        CASE WHEN i.codigo_postal_id IS NULL THEN ''DELETE'' WHEN d.codigo_postal_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.codigo_postal_id IS NOT NULL THEN (SELECT d.codigo_postal_id, d.ciudad_id, d.codigo, d.colonia, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.codigo_postal_id, v.ciudad_id, v.codigo, v.colonia, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.codigos_postales AS v WHERE v.codigo_postal_id=i.codigo_postal_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.codigo_postal_id=i.codigo_postal_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_sangre_control ON dbo.tipos_sangre
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_sangre_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_sangre_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_sangre_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_sangre_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_sangre_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_sangre AS v JOIN inserted AS i ON i.tipo_sangre_id=v.tipo_sangre_id
    LEFT JOIN deleted AS d ON d.tipo_sangre_id=i.tipo_sangre_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_sangre'',COALESCE(i.tipo_sangre_id,d.tipo_sangre_id),
        CASE WHEN i.tipo_sangre_id IS NULL THEN ''DELETE'' WHEN d.tipo_sangre_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_sangre_id IS NOT NULL THEN (SELECT d.tipo_sangre_id, d.tipo, d.descripcion, d.es_donante_universal, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_sangre_id, v.tipo, v.descripcion, v.es_donante_universal, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_sangre AS v WHERE v.tipo_sangre_id=i.tipo_sangre_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_sangre_id=i.tipo_sangre_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_generos_control ON dbo.generos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_generos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.genero_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.genero_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.genero_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.genero_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.generos AS v JOIN inserted AS i ON i.genero_id=v.genero_id
    LEFT JOIN deleted AS d ON d.genero_id=i.genero_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''generos'',COALESCE(i.genero_id,d.genero_id),
        CASE WHEN i.genero_id IS NULL THEN ''DELETE'' WHEN d.genero_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.genero_id IS NOT NULL THEN (SELECT d.genero_id, d.nombre_genero, d.abreviatura, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.genero_id, v.nombre_genero, v.abreviatura, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.generos AS v WHERE v.genero_id=i.genero_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.genero_id=i.genero_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_estados_civiles_control ON dbo.estados_civiles
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_estados_civiles_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.estado_civil_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.estado_civil_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.estado_civil_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.estado_civil_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.estados_civiles AS v JOIN inserted AS i ON i.estado_civil_id=v.estado_civil_id
    LEFT JOIN deleted AS d ON d.estado_civil_id=i.estado_civil_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''estados_civiles'',COALESCE(i.estado_civil_id,d.estado_civil_id),
        CASE WHEN i.estado_civil_id IS NULL THEN ''DELETE'' WHEN d.estado_civil_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.estado_civil_id IS NOT NULL THEN (SELECT d.estado_civil_id, d.nombre, d.abreviatura, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.estado_civil_id, v.nombre, v.abreviatura, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.estados_civiles AS v WHERE v.estado_civil_id=i.estado_civil_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.estado_civil_id=i.estado_civil_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_ocupaciones_control ON dbo.ocupaciones
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_ocupaciones_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.ocupacion_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.ocupacion_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.ocupacion_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.ocupacion_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.ocupaciones AS v JOIN inserted AS i ON i.ocupacion_id=v.ocupacion_id
    LEFT JOIN deleted AS d ON d.ocupacion_id=i.ocupacion_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''ocupaciones'',COALESCE(i.ocupacion_id,d.ocupacion_id),
        CASE WHEN i.ocupacion_id IS NULL THEN ''DELETE'' WHEN d.ocupacion_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.ocupacion_id IS NOT NULL THEN (SELECT d.ocupacion_id, d.nombre, d.sector, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.ocupacion_id, v.nombre, v.sector, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.ocupaciones AS v WHERE v.ocupacion_id=i.ocupacion_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.ocupacion_id=i.ocupacion_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_monedas_control ON dbo.monedas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_monedas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.moneda_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.moneda_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.moneda_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.moneda_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.monedas AS v JOIN inserted AS i ON i.moneda_id=v.moneda_id
    LEFT JOIN deleted AS d ON d.moneda_id=i.moneda_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''monedas'',COALESCE(i.moneda_id,d.moneda_id),
        CASE WHEN i.moneda_id IS NULL THEN ''DELETE'' WHEN d.moneda_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.moneda_id IS NOT NULL THEN (SELECT d.moneda_id, d.nombre, d.codigo_iso, d.simbolo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.moneda_id, v.nombre, v.codigo_iso, v.simbolo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.monedas AS v WHERE v.moneda_id=i.moneda_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.moneda_id=i.moneda_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_unidades_medida_control ON dbo.unidades_medida
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_unidades_medida_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.unidad_medida_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.unidad_medida_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.unidad_medida_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.unidad_medida_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.unidades_medida AS v JOIN inserted AS i ON i.unidad_medida_id=v.unidad_medida_id
    LEFT JOIN deleted AS d ON d.unidad_medida_id=i.unidad_medida_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''unidades_medida'',COALESCE(i.unidad_medida_id,d.unidad_medida_id),
        CASE WHEN i.unidad_medida_id IS NULL THEN ''DELETE'' WHEN d.unidad_medida_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.unidad_medida_id IS NOT NULL THEN (SELECT d.unidad_medida_id, d.nombre, d.abreviatura, d.tipo_unidad, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.unidad_medida_id, v.nombre, v.abreviatura, v.tipo_unidad, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.unidades_medida AS v WHERE v.unidad_medida_id=i.unidad_medida_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.unidad_medida_id=i.unidad_medida_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_movimiento_inventario_control ON dbo.tipos_movimiento_inventario
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_movimiento_inventario_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    IF EXISTS(SELECT 1 FROM inserted AS i JOIN deleted AS d ON d.tipo_movimiento_id=i.tipo_movimiento_id WHERE i.afecta_signo<>d.afecta_signo AND (EXISTS(SELECT 1 FROM dbo.movimientos_inventario_farmacia AS m WITH (UPDLOCK,HOLDLOCK) WHERE m.tipo_movimiento_id=i.tipo_movimiento_id) OR EXISTS(SELECT 1 FROM dbo.movimientos_inventario_insumos AS m WITH (UPDLOCK,HOLDLOCK) WHERE m.tipo_movimiento_id=i.tipo_movimiento_id))) THROW 51201,N''No se puede cambiar el signo de un tipo de movimiento ya utilizado.'',1;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_movimiento_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_movimiento_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_movimiento_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_movimiento_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_movimiento_inventario AS v JOIN inserted AS i ON i.tipo_movimiento_id=v.tipo_movimiento_id
    LEFT JOIN deleted AS d ON d.tipo_movimiento_id=i.tipo_movimiento_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_movimiento_inventario'',COALESCE(i.tipo_movimiento_id,d.tipo_movimiento_id),
        CASE WHEN i.tipo_movimiento_id IS NULL THEN ''DELETE'' WHEN d.tipo_movimiento_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_movimiento_id IS NOT NULL THEN (SELECT d.tipo_movimiento_id, d.nombre, d.afecta_signo, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_movimiento_id, v.nombre, v.afecta_signo, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_movimiento_inventario AS v WHERE v.tipo_movimiento_id=i.tipo_movimiento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_movimiento_id=i.tipo_movimiento_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_hospitales_control ON dbo.hospitales
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_hospitales_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.hospitales AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.codigos_postales AS p WITH (UPDLOCK,HOLDLOCK) ON p.codigo_postal_id=h.codigo_postal_id WHERE (h.ciudad_id IS NOT NULL AND h.ciudad_id<>p.ciudad_id) AND (h.hospital_id IN (SELECT hospital_id FROM inserted UNION SELECT hospital_id FROM deleted))) THROW 51100,N''La ciudad del hospital debe coincidir con su codigo postal.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.hospital_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.hospital_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.hospital_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.hospital_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.hospitales AS v JOIN inserted AS i ON i.hospital_id=v.hospital_id
    LEFT JOIN deleted AS d ON d.hospital_id=i.hospital_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''hospitales'',COALESCE(i.hospital_id,d.hospital_id),
        CASE WHEN i.hospital_id IS NULL THEN ''DELETE'' WHEN d.hospital_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.hospital_id IS NOT NULL THEN (SELECT d.hospital_id, d.nombre_hospital, d.rfc, d.direccion, d.ciudad_id, d.codigo_postal_id, d.telefono, d.correo, d.fecha_apertura, d.nivel_atencion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.hospital_id, v.nombre_hospital, v.rfc, v.direccion, v.ciudad_id, v.codigo_postal_id, v.telefono, v.correo, v.fecha_apertura, v.nivel_atencion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.hospitales AS v WHERE v.hospital_id=i.hospital_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.hospital_id=i.hospital_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_edificios_control ON dbo.edificios
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_edificios_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.citas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultorios AS s WITH (UPDLOCK,HOLDLOCK) ON s.consultorio_id=c.consultorio_id JOIN dbo.v_areas_hospital AS a WITH (UPDLOCK,HOLDLOCK) ON a.area_id=s.area_id WHERE (c.hospital_id<>a.hospital_id) AND (a.area_id IN (SELECT la.area_id FROM dbo.areas AS la WITH (HOLDLOCK) JOIN dbo.pisos AS lp WITH (HOLDLOCK) ON lp.piso_id=la.piso_id WHERE lp.edificio_id IN (SELECT edificio_id FROM inserted UNION SELECT edificio_id FROM deleted)))) THROW 51103,N''El consultorio debe pertenecer al hospital de la cita.'',1;
IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE (a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) AND (v.area_id IN (SELECT la.area_id FROM dbo.areas AS la WITH (HOLDLOCK) JOIN dbo.pisos AS lp WITH (HOLDLOCK) ON lp.piso_id=la.piso_id WHERE lp.edificio_id IN (SELECT edificio_id FROM inserted UNION SELECT edificio_id FROM deleted)))) THROW 51111,N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'',1;
IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE (c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) AND (v.area_id IN (SELECT la.area_id FROM dbo.areas AS la WITH (HOLDLOCK) JOIN dbo.pisos AS lp WITH (HOLDLOCK) ON lp.piso_id=la.piso_id WHERE lp.edificio_id IN (SELECT edificio_id FROM inserted UNION SELECT edificio_id FROM deleted)))) THROW 51112,N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.edificio_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.edificio_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.edificio_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.edificio_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.edificios AS v JOIN inserted AS i ON i.edificio_id=v.edificio_id
    LEFT JOIN deleted AS d ON d.edificio_id=i.edificio_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''edificios'',COALESCE(i.edificio_id,d.edificio_id),
        CASE WHEN i.edificio_id IS NULL THEN ''DELETE'' WHEN d.edificio_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.edificio_id IS NOT NULL THEN (SELECT d.edificio_id, d.hospital_id, d.nombre_edificio, d.num_pisos, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.edificio_id, v.hospital_id, v.nombre_edificio, v.num_pisos, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.edificios AS v WHERE v.edificio_id=i.edificio_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.edificio_id=i.edificio_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_pisos_control ON dbo.pisos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_pisos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.citas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultorios AS s WITH (UPDLOCK,HOLDLOCK) ON s.consultorio_id=c.consultorio_id JOIN dbo.v_areas_hospital AS a WITH (UPDLOCK,HOLDLOCK) ON a.area_id=s.area_id WHERE (c.hospital_id<>a.hospital_id) AND (a.area_id IN (SELECT la.area_id FROM dbo.areas AS la WITH (HOLDLOCK) WHERE la.piso_id IN (SELECT piso_id FROM inserted UNION SELECT piso_id FROM deleted)))) THROW 51103,N''El consultorio debe pertenecer al hospital de la cita.'',1;
IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE (a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) AND (v.area_id IN (SELECT la.area_id FROM dbo.areas AS la WITH (HOLDLOCK) WHERE la.piso_id IN (SELECT piso_id FROM inserted UNION SELECT piso_id FROM deleted)))) THROW 51111,N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'',1;
IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE (c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) AND (v.area_id IN (SELECT la.area_id FROM dbo.areas AS la WITH (HOLDLOCK) WHERE la.piso_id IN (SELECT piso_id FROM inserted UNION SELECT piso_id FROM deleted)))) THROW 51112,N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.piso_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.piso_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.piso_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.piso_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.pisos AS v JOIN inserted AS i ON i.piso_id=v.piso_id
    LEFT JOIN deleted AS d ON d.piso_id=i.piso_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''pisos'',COALESCE(i.piso_id,d.piso_id),
        CASE WHEN i.piso_id IS NULL THEN ''DELETE'' WHEN d.piso_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.piso_id IS NOT NULL THEN (SELECT d.piso_id, d.edificio_id, d.numero_piso, d.nombre, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.piso_id, v.edificio_id, v.numero_piso, v.nombre, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.pisos AS v WHERE v.piso_id=i.piso_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.piso_id=i.piso_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_areas_control ON dbo.areas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_areas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.citas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultorios AS s WITH (UPDLOCK,HOLDLOCK) ON s.consultorio_id=c.consultorio_id JOIN dbo.v_areas_hospital AS a WITH (UPDLOCK,HOLDLOCK) ON a.area_id=s.area_id WHERE (c.hospital_id<>a.hospital_id) AND (a.area_id IN (SELECT area_id FROM inserted UNION SELECT area_id FROM deleted))) THROW 51103,N''El consultorio debe pertenecer al hospital de la cita.'',1;
IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE (a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) AND (v.area_id IN (SELECT area_id FROM inserted UNION SELECT area_id FROM deleted))) THROW 51111,N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'',1;
IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE (c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) AND (v.area_id IN (SELECT area_id FROM inserted UNION SELECT area_id FROM deleted))) THROW 51112,N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.area_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.area_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.area_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.area_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.areas AS v JOIN inserted AS i ON i.area_id=v.area_id
    LEFT JOIN deleted AS d ON d.area_id=i.area_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''areas'',COALESCE(i.area_id,d.area_id),
        CASE WHEN i.area_id IS NULL THEN ''DELETE'' WHEN d.area_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.area_id IS NOT NULL THEN (SELECT d.area_id, d.piso_id, d.nombre_area, d.tipo_area, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.area_id, v.piso_id, v.nombre_area, v.tipo_area, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.areas AS v WHERE v.area_id=i.area_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.area_id=i.area_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_consultorios_control ON dbo.consultorios
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_consultorios_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.citas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultorios AS s WITH (UPDLOCK,HOLDLOCK) ON s.consultorio_id=c.consultorio_id JOIN dbo.v_areas_hospital AS a WITH (UPDLOCK,HOLDLOCK) ON a.area_id=s.area_id WHERE (c.hospital_id<>a.hospital_id) AND (s.consultorio_id IN (SELECT consultorio_id FROM inserted UNION SELECT consultorio_id FROM deleted))) THROW 51103,N''El consultorio debe pertenecer al hospital de la cita.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.consultorio_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.consultorio_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.consultorio_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.consultorio_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.consultorios AS v JOIN inserted AS i ON i.consultorio_id=v.consultorio_id
    LEFT JOIN deleted AS d ON d.consultorio_id=i.consultorio_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''consultorios'',COALESCE(i.consultorio_id,d.consultorio_id),
        CASE WHEN i.consultorio_id IS NULL THEN ''DELETE'' WHEN d.consultorio_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.consultorio_id IS NOT NULL THEN (SELECT d.consultorio_id, d.area_id, d.numero_consultorio, d.capacidad, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.consultorio_id, v.area_id, v.numero_consultorio, v.capacidad, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.consultorios AS v WHERE v.consultorio_id=i.consultorio_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.consultorio_id=i.consultorio_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_quirofanos_control ON dbo.quirofanos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_quirofanos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE (c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) AND (q.quirofano_id IN (SELECT quirofano_id FROM inserted UNION SELECT quirofano_id FROM deleted))) THROW 51112,N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.quirofano_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.quirofano_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.quirofano_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.quirofano_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.quirofanos AS v JOIN inserted AS i ON i.quirofano_id=v.quirofano_id
    LEFT JOIN deleted AS d ON d.quirofano_id=i.quirofano_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''quirofanos'',COALESCE(i.quirofano_id,d.quirofano_id),
        CASE WHEN i.quirofano_id IS NULL THEN ''DELETE'' WHEN d.quirofano_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.quirofano_id IS NOT NULL THEN (SELECT d.quirofano_id, d.area_id, d.numero_quirofano, d.tipo_quirofano, d.equipado_para, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.quirofano_id, v.area_id, v.numero_quirofano, v.tipo_quirofano, v.equipado_para, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.quirofanos AS v WHERE v.quirofano_id=i.quirofano_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.quirofano_id=i.quirofano_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_habitaciones_control ON dbo.habitaciones
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_habitaciones_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE (a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) AND (r.habitacion_id IN (SELECT habitacion_id FROM inserted UNION SELECT habitacion_id FROM deleted))) THROW 51111,N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.habitacion_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.habitacion_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.habitacion_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.habitacion_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.habitaciones AS v JOIN inserted AS i ON i.habitacion_id=v.habitacion_id
    LEFT JOIN deleted AS d ON d.habitacion_id=i.habitacion_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''habitaciones'',COALESCE(i.habitacion_id,d.habitacion_id),
        CASE WHEN i.habitacion_id IS NULL THEN ''DELETE'' WHEN d.habitacion_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.habitacion_id IS NOT NULL THEN (SELECT d.habitacion_id, d.area_id, d.numero_habitacion, d.tipo_habitacion, d.capacidad_camas, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.habitacion_id, v.area_id, v.numero_habitacion, v.tipo_habitacion, v.capacidad_camas, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.habitaciones AS v WHERE v.habitacion_id=i.habitacion_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.habitacion_id=i.habitacion_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_camas_control ON dbo.camas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_camas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE (a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) AND (c.cama_id IN (SELECT cama_id FROM inserted UNION SELECT cama_id FROM deleted))) THROW 51111,N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'',1;
    UPDATE c WITH (UPDLOCK) SET estatus_cama=x.nuevo
FROM dbo.camas AS c CROSS APPLY (
SELECT CASE WHEN EXISTS(SELECT 1 FROM dbo.hospitalizaciones AS h WITH (HOLDLOCK) WHERE h.cama_id=c.cama_id AND h.activo=1 AND h.fecha_egreso IS NULL) THEN ''ocupada'' WHEN c.estatus_cama=''ocupada'' THEN ''disponible'' ELSE c.estatus_cama END AS nuevo
) AS x WHERE c.estatus_cama<>x.nuevo AND (c.cama_id IN (SELECT cama_id FROM inserted UNION SELECT cama_id FROM deleted));
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.cama_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.cama_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.cama_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.cama_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.camas AS v JOIN inserted AS i ON i.cama_id=v.cama_id
    LEFT JOIN deleted AS d ON d.cama_id=i.cama_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''camas'',COALESCE(i.cama_id,d.cama_id),
        CASE WHEN i.cama_id IS NULL THEN ''DELETE'' WHEN d.cama_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.cama_id IS NOT NULL THEN (SELECT d.cama_id, d.habitacion_id, d.numero_cama, d.estatus_cama, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.cama_id, v.habitacion_id, v.numero_cama, v.estatus_cama, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.camas AS v WHERE v.cama_id=i.cama_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.cama_id=i.cama_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_almacenes_control ON dbo.almacenes
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_almacenes_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.almacen_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.almacen_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.almacen_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.almacen_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.almacenes AS v JOIN inserted AS i ON i.almacen_id=v.almacen_id
    LEFT JOIN deleted AS d ON d.almacen_id=i.almacen_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''almacenes'',COALESCE(i.almacen_id,d.almacen_id),
        CASE WHEN i.almacen_id IS NULL THEN ''DELETE'' WHEN d.almacen_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.almacen_id IS NOT NULL THEN (SELECT d.almacen_id, d.hospital_id, d.nombre_almacen, d.tipo_almacen, d.ubicacion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.almacen_id, v.hospital_id, v.nombre_almacen, v.tipo_almacen, v.ubicacion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.almacenes AS v WHERE v.almacen_id=i.almacen_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.almacen_id=i.almacen_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_departamentos_rh_control ON dbo.departamentos_rh
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_departamentos_rh_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.empleados AS e WITH (UPDLOCK,HOLDLOCK) JOIN dbo.departamentos_rh AS d WITH (UPDLOCK,HOLDLOCK) ON d.departamento_id=e.departamento_id WHERE (e.hospital_id<>d.hospital_id) AND (d.departamento_id IN (SELECT departamento_id FROM inserted UNION SELECT departamento_id FROM deleted))) THROW 51101,N''El departamento debe pertenecer al hospital del empleado.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.departamento_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.departamento_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.departamento_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.departamento_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.departamentos_rh AS v JOIN inserted AS i ON i.departamento_id=v.departamento_id
    LEFT JOIN deleted AS d ON d.departamento_id=i.departamento_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''departamentos_rh'',COALESCE(i.departamento_id,d.departamento_id),
        CASE WHEN i.departamento_id IS NULL THEN ''DELETE'' WHEN d.departamento_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.departamento_id IS NOT NULL THEN (SELECT d.departamento_id, d.hospital_id, d.nombre_departamento, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.departamento_id, v.hospital_id, v.nombre_departamento, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.departamentos_rh AS v WHERE v.departamento_id=i.departamento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.departamento_id=i.departamento_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_puestos_control ON dbo.puestos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_puestos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.puesto_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.puesto_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.puesto_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.puesto_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.puestos AS v JOIN inserted AS i ON i.puesto_id=v.puesto_id
    LEFT JOIN deleted AS d ON d.puesto_id=i.puesto_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''puestos'',COALESCE(i.puesto_id,d.puesto_id),
        CASE WHEN i.puesto_id IS NULL THEN ''DELETE'' WHEN d.puesto_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.puesto_id IS NOT NULL THEN (SELECT d.puesto_id, d.nombre_puesto, d.nivel_jerarquico, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.puesto_id, v.nombre_puesto, v.nivel_jerarquico, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.puestos AS v WHERE v.puesto_id=i.puesto_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.puesto_id=i.puesto_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_contrato_control ON dbo.tipos_contrato
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_contrato_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_contrato_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_contrato_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_contrato_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_contrato_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_contrato AS v JOIN inserted AS i ON i.tipo_contrato_id=v.tipo_contrato_id
    LEFT JOIN deleted AS d ON d.tipo_contrato_id=i.tipo_contrato_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_contrato'',COALESCE(i.tipo_contrato_id,d.tipo_contrato_id),
        CASE WHEN i.tipo_contrato_id IS NULL THEN ''DELETE'' WHEN d.tipo_contrato_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_contrato_id IS NOT NULL THEN (SELECT d.tipo_contrato_id, d.nombre, d.descripcion, d.duracion_meses, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_contrato_id, v.nombre, v.descripcion, v.duracion_meses, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_contrato AS v WHERE v.tipo_contrato_id=i.tipo_contrato_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_contrato_id=i.tipo_contrato_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_empleados_control ON dbo.empleados
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_empleados_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.empleados AS e WITH (UPDLOCK,HOLDLOCK) JOIN dbo.departamentos_rh AS d WITH (UPDLOCK,HOLDLOCK) ON d.departamento_id=e.departamento_id WHERE (e.hospital_id<>d.hospital_id) AND (e.empleado_id IN (SELECT empleado_id FROM inserted UNION SELECT empleado_id FROM deleted))) THROW 51101,N''El departamento debe pertenecer al hospital del empleado.'',1;
IF EXISTS (SELECT 1 FROM dbo.horarios_empleados AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.empleados AS e WITH (UPDLOCK,HOLDLOCK) ON e.empleado_id=h.empleado_id JOIN dbo.turnos AS t WITH (UPDLOCK,HOLDLOCK) ON t.turno_id=h.turno_id WHERE (e.hospital_id<>t.hospital_id) AND (e.empleado_id IN (SELECT empleado_id FROM inserted UNION SELECT empleado_id FROM deleted))) THROW 51102,N''El turno debe pertenecer al hospital del empleado.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.empleado_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.empleado_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.empleado_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.empleado_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.empleados AS v JOIN inserted AS i ON i.empleado_id=v.empleado_id
    LEFT JOIN deleted AS d ON d.empleado_id=i.empleado_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''empleados'',COALESCE(i.empleado_id,d.empleado_id),
        CASE WHEN i.empleado_id IS NULL THEN ''DELETE'' WHEN d.empleado_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.empleado_id IS NOT NULL THEN (SELECT d.empleado_id, d.hospital_id, d.departamento_id, d.puesto_id, d.nombre, d.apellido_paterno, d.apellido_materno, d.fecha_nacimiento, d.genero_id, d.curp, d.rfc, d.telefono, d.correo, d.direccion, d.fecha_ingreso, d.tipo_identificacion, d.numero_identificacion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.empleado_id, v.hospital_id, v.departamento_id, v.puesto_id, v.nombre, v.apellido_paterno, v.apellido_materno, v.fecha_nacimiento, v.genero_id, v.curp, v.rfc, v.telefono, v.correo, v.direccion, v.fecha_ingreso, v.tipo_identificacion, v.numero_identificacion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.empleados AS v WHERE v.empleado_id=i.empleado_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.empleado_id=i.empleado_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_especialidades_medicas_control ON dbo.especialidades_medicas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_especialidades_medicas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.especialidad_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.especialidad_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.especialidad_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.especialidad_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.especialidades_medicas AS v JOIN inserted AS i ON i.especialidad_id=v.especialidad_id
    LEFT JOIN deleted AS d ON d.especialidad_id=i.especialidad_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''especialidades_medicas'',COALESCE(i.especialidad_id,d.especialidad_id),
        CASE WHEN i.especialidad_id IS NULL THEN ''DELETE'' WHEN d.especialidad_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.especialidad_id IS NOT NULL THEN (SELECT d.especialidad_id, d.nombre_especialidad, d.descripcion, d.requiere_subespecialidad, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.especialidad_id, v.nombre_especialidad, v.descripcion, v.requiere_subespecialidad, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.especialidades_medicas AS v WHERE v.especialidad_id=i.especialidad_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.especialidad_id=i.especialidad_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_doctores_control ON dbo.doctores
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_doctores_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.doctor_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.doctor_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.doctor_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.doctor_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.doctores AS v JOIN inserted AS i ON i.doctor_id=v.doctor_id
    LEFT JOIN deleted AS d ON d.doctor_id=i.doctor_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''doctores'',COALESCE(i.doctor_id,d.doctor_id),
        CASE WHEN i.doctor_id IS NULL THEN ''DELETE'' WHEN d.doctor_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.doctor_id IS NOT NULL THEN (SELECT d.doctor_id, d.empleado_id, d.cedula_profesional, d.universidad, d.anos_experiencia, d.biografia, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.doctor_id, v.empleado_id, v.cedula_profesional, v.universidad, v.anos_experiencia, v.biografia, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.doctores AS v WHERE v.doctor_id=i.doctor_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.doctor_id=i.doctor_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_doctores_especialidades_control ON dbo.doctores_especialidades
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_doctores_especialidades_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.doctores_especialidades_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.doctores_especialidades_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.doctores_especialidades_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.doctores_especialidades_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.doctores_especialidades AS v JOIN inserted AS i ON i.doctores_especialidades_id=v.doctores_especialidades_id
    LEFT JOIN deleted AS d ON d.doctores_especialidades_id=i.doctores_especialidades_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''doctores_especialidades'',COALESCE(i.doctores_especialidades_id,d.doctores_especialidades_id),
        CASE WHEN i.doctores_especialidades_id IS NULL THEN ''DELETE'' WHEN d.doctores_especialidades_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.doctores_especialidades_id IS NOT NULL THEN (SELECT d.doctores_especialidades_id, d.doctor_id, d.especialidad_id, d.es_principal, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.doctores_especialidades_id, v.doctor_id, v.especialidad_id, v.es_principal, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.doctores_especialidades AS v WHERE v.doctores_especialidades_id=i.doctores_especialidades_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.doctores_especialidades_id=i.doctores_especialidades_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_cedulas_profesionales_control ON dbo.cedulas_profesionales
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_cedulas_profesionales_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.cedula_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.cedula_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.cedula_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.cedula_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.cedulas_profesionales AS v JOIN inserted AS i ON i.cedula_id=v.cedula_id
    LEFT JOIN deleted AS d ON d.cedula_id=i.cedula_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''cedulas_profesionales'',COALESCE(i.cedula_id,d.cedula_id),
        CASE WHEN i.cedula_id IS NULL THEN ''DELETE'' WHEN d.cedula_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.cedula_id IS NOT NULL THEN (SELECT d.cedula_id, d.doctor_id, d.numero_cedula, d.tipo_cedula, d.fecha_expedicion, d.institucion_emisora, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.cedula_id, v.doctor_id, v.numero_cedula, v.tipo_cedula, v.fecha_expedicion, v.institucion_emisora, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.cedulas_profesionales AS v WHERE v.cedula_id=i.cedula_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.cedula_id=i.cedula_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_turnos_control ON dbo.turnos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_turnos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.horarios_empleados AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.empleados AS e WITH (UPDLOCK,HOLDLOCK) ON e.empleado_id=h.empleado_id JOIN dbo.turnos AS t WITH (UPDLOCK,HOLDLOCK) ON t.turno_id=h.turno_id WHERE (e.hospital_id<>t.hospital_id) AND (t.turno_id IN (SELECT turno_id FROM inserted UNION SELECT turno_id FROM deleted))) THROW 51102,N''El turno debe pertenecer al hospital del empleado.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.turno_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.turno_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.turno_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.turno_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.turnos AS v JOIN inserted AS i ON i.turno_id=v.turno_id
    LEFT JOIN deleted AS d ON d.turno_id=i.turno_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''turnos'',COALESCE(i.turno_id,d.turno_id),
        CASE WHEN i.turno_id IS NULL THEN ''DELETE'' WHEN d.turno_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.turno_id IS NOT NULL THEN (SELECT d.turno_id, d.hospital_id, d.nombre_turno, d.hora_inicio, d.hora_fin, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.turno_id, v.hospital_id, v.nombre_turno, v.hora_inicio, v.hora_fin, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.turnos AS v WHERE v.turno_id=i.turno_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.turno_id=i.turno_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_horarios_empleados_control ON dbo.horarios_empleados
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_horarios_empleados_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.horarios_empleados AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.empleados AS e WITH (UPDLOCK,HOLDLOCK) ON e.empleado_id=h.empleado_id JOIN dbo.turnos AS t WITH (UPDLOCK,HOLDLOCK) ON t.turno_id=h.turno_id WHERE (e.hospital_id<>t.hospital_id) AND (h.horario_id IN (SELECT horario_id FROM inserted UNION SELECT horario_id FROM deleted))) THROW 51102,N''El turno debe pertenecer al hospital del empleado.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.horario_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.horario_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.horario_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.horario_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.horarios_empleados AS v JOIN inserted AS i ON i.horario_id=v.horario_id
    LEFT JOIN deleted AS d ON d.horario_id=i.horario_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''horarios_empleados'',COALESCE(i.horario_id,d.horario_id),
        CASE WHEN i.horario_id IS NULL THEN ''DELETE'' WHEN d.horario_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.horario_id IS NOT NULL THEN (SELECT d.horario_id, d.empleado_id, d.turno_id, d.dia_semana, d.hora_entrada, d.hora_salida, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.horario_id, v.empleado_id, v.turno_id, v.dia_semana, v.hora_entrada, v.hora_salida, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.horarios_empleados AS v WHERE v.horario_id=i.horario_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.horario_id=i.horario_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_contratos_laborales_control ON dbo.contratos_laborales
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_contratos_laborales_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.contrato_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.contrato_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.contrato_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.contrato_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.contratos_laborales AS v JOIN inserted AS i ON i.contrato_id=v.contrato_id
    LEFT JOIN deleted AS d ON d.contrato_id=i.contrato_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''contratos_laborales'',COALESCE(i.contrato_id,d.contrato_id),
        CASE WHEN i.contrato_id IS NULL THEN ''DELETE'' WHEN d.contrato_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.contrato_id IS NOT NULL THEN (SELECT d.contrato_id, d.empleado_id, d.tipo_contrato_id, d.fecha_inicio, d.fecha_fin, d.salario_base, d.moneda_id, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.contrato_id, v.empleado_id, v.tipo_contrato_id, v.fecha_inicio, v.fecha_fin, v.salario_base, v.moneda_id, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.contratos_laborales AS v WHERE v.contrato_id=i.contrato_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.contrato_id=i.contrato_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_nominas_control ON dbo.nominas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_nominas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.nomina_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.nomina_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.nomina_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.nomina_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.nominas AS v JOIN inserted AS i ON i.nomina_id=v.nomina_id
    LEFT JOIN deleted AS d ON d.nomina_id=i.nomina_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''nominas'',COALESCE(i.nomina_id,d.nomina_id),
        CASE WHEN i.nomina_id IS NULL THEN ''DELETE'' WHEN d.nomina_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.nomina_id IS NOT NULL THEN (SELECT d.nomina_id, d.empleado_id, d.periodo_inicio, d.periodo_fin, d.percepciones, d.deducciones, d.neto_pagar, d.fecha_pago, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.nomina_id, v.empleado_id, v.periodo_inicio, v.periodo_fin, v.percepciones, v.deducciones, v.neto_pagar, v.fecha_pago, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.nominas AS v WHERE v.nomina_id=i.nomina_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.nomina_id=i.nomina_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_asistencias_control ON dbo.asistencias
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_asistencias_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.asistencia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.asistencia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.asistencia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.asistencia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.asistencias AS v JOIN inserted AS i ON i.asistencia_id=v.asistencia_id
    LEFT JOIN deleted AS d ON d.asistencia_id=i.asistencia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''asistencias'',COALESCE(i.asistencia_id,d.asistencia_id),
        CASE WHEN i.asistencia_id IS NULL THEN ''DELETE'' WHEN d.asistencia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.asistencia_id IS NOT NULL THEN (SELECT d.asistencia_id, d.empleado_id, d.fecha, d.hora_entrada, d.hora_salida, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.asistencia_id, v.empleado_id, v.fecha, v.hora_entrada, v.hora_salida, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.asistencias AS v WHERE v.asistencia_id=i.asistencia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.asistencia_id=i.asistencia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_vacaciones_permisos_control ON dbo.vacaciones_permisos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_vacaciones_permisos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.permiso_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.permiso_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.permiso_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.permiso_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.vacaciones_permisos AS v JOIN inserted AS i ON i.permiso_id=v.permiso_id
    LEFT JOIN deleted AS d ON d.permiso_id=i.permiso_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''vacaciones_permisos'',COALESCE(i.permiso_id,d.permiso_id),
        CASE WHEN i.permiso_id IS NULL THEN ''DELETE'' WHEN d.permiso_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.permiso_id IS NOT NULL THEN (SELECT d.permiso_id, d.empleado_id, d.tipo, d.fecha_inicio, d.fecha_fin, d.motivo, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.permiso_id, v.empleado_id, v.tipo, v.fecha_inicio, v.fecha_fin, v.motivo, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.vacaciones_permisos AS v WHERE v.permiso_id=i.permiso_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.permiso_id=i.permiso_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_capacitaciones_control ON dbo.capacitaciones
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_capacitaciones_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.capacitacion_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.capacitacion_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.capacitacion_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.capacitacion_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.capacitaciones AS v JOIN inserted AS i ON i.capacitacion_id=v.capacitacion_id
    LEFT JOIN deleted AS d ON d.capacitacion_id=i.capacitacion_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''capacitaciones'',COALESCE(i.capacitacion_id,d.capacitacion_id),
        CASE WHEN i.capacitacion_id IS NULL THEN ''DELETE'' WHEN d.capacitacion_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.capacitacion_id IS NOT NULL THEN (SELECT d.capacitacion_id, d.empleado_id, d.nombre_curso, d.institucion, d.fecha_inicio, d.fecha_fin, d.horas_duracion, d.certificado, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.capacitacion_id, v.empleado_id, v.nombre_curso, v.institucion, v.fecha_inicio, v.fecha_fin, v.horas_duracion, v.certificado, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.capacitaciones AS v WHERE v.capacitacion_id=i.capacitacion_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.capacitacion_id=i.capacitacion_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_pacientes_control ON dbo.pacientes
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_pacientes_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.paciente_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.paciente_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.paciente_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.paciente_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.pacientes AS v JOIN inserted AS i ON i.paciente_id=v.paciente_id
    LEFT JOIN deleted AS d ON d.paciente_id=i.paciente_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''pacientes'',COALESCE(i.paciente_id,d.paciente_id),
        CASE WHEN i.paciente_id IS NULL THEN ''DELETE'' WHEN d.paciente_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.paciente_id IS NOT NULL THEN (SELECT d.paciente_id, d.nombre, d.apellido_paterno, d.apellido_materno, d.fecha_nacimiento, d.genero_id, d.tipo_sangre_id, d.estado_civil_id, d.curp, d.rfc, d.telefono, d.correo, d.direccion, d.ciudad_id, d.tipo_identificacion, d.numero_identificacion, d.pais_nacionalidad_id, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.paciente_id, v.nombre, v.apellido_paterno, v.apellido_materno, v.fecha_nacimiento, v.genero_id, v.tipo_sangre_id, v.estado_civil_id, v.curp, v.rfc, v.telefono, v.correo, v.direccion, v.ciudad_id, v.tipo_identificacion, v.numero_identificacion, v.pais_nacionalidad_id, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.pacientes AS v WHERE v.paciente_id=i.paciente_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.paciente_id=i.paciente_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_contactos_emergencia_control ON dbo.contactos_emergencia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_contactos_emergencia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.contacto_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.contacto_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.contacto_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.contacto_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.contactos_emergencia AS v JOIN inserted AS i ON i.contacto_id=v.contacto_id
    LEFT JOIN deleted AS d ON d.contacto_id=i.contacto_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''contactos_emergencia'',COALESCE(i.contacto_id,d.contacto_id),
        CASE WHEN i.contacto_id IS NULL THEN ''DELETE'' WHEN d.contacto_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.contacto_id IS NOT NULL THEN (SELECT d.contacto_id, d.paciente_id, d.nombre_contacto, d.parentesco, d.telefono, d.correo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.contacto_id, v.paciente_id, v.nombre_contacto, v.parentesco, v.telefono, v.correo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.contactos_emergencia AS v WHERE v.contacto_id=i.contacto_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.contacto_id=i.contacto_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_alergias_control ON dbo.alergias
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_alergias_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.alergia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.alergia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.alergia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.alergia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.alergias AS v JOIN inserted AS i ON i.alergia_id=v.alergia_id
    LEFT JOIN deleted AS d ON d.alergia_id=i.alergia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''alergias'',COALESCE(i.alergia_id,d.alergia_id),
        CASE WHEN i.alergia_id IS NULL THEN ''DELETE'' WHEN d.alergia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.alergia_id IS NOT NULL THEN (SELECT d.alergia_id, d.nombre_alergia, d.tipo_alergia, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.alergia_id, v.nombre_alergia, v.tipo_alergia, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.alergias AS v WHERE v.alergia_id=i.alergia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.alergia_id=i.alergia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_pacientes_alergias_control ON dbo.pacientes_alergias
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_pacientes_alergias_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.pacientes_alergias_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.pacientes_alergias_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.pacientes_alergias_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.pacientes_alergias_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.pacientes_alergias AS v JOIN inserted AS i ON i.pacientes_alergias_id=v.pacientes_alergias_id
    LEFT JOIN deleted AS d ON d.pacientes_alergias_id=i.pacientes_alergias_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''pacientes_alergias'',COALESCE(i.pacientes_alergias_id,d.pacientes_alergias_id),
        CASE WHEN i.pacientes_alergias_id IS NULL THEN ''DELETE'' WHEN d.pacientes_alergias_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.pacientes_alergias_id IS NOT NULL THEN (SELECT d.pacientes_alergias_id, d.paciente_id, d.alergia_id, d.severidad, d.fecha_diagnostico, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.pacientes_alergias_id, v.paciente_id, v.alergia_id, v.severidad, v.fecha_diagnostico, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.pacientes_alergias AS v WHERE v.pacientes_alergias_id=i.pacientes_alergias_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.pacientes_alergias_id=i.pacientes_alergias_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_antecedentes_medicos_familiares_control ON dbo.antecedentes_medicos_familiares
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_antecedentes_medicos_familiares_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.antecedente_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.antecedente_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.antecedente_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.antecedente_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.antecedentes_medicos_familiares AS v JOIN inserted AS i ON i.antecedente_id=v.antecedente_id
    LEFT JOIN deleted AS d ON d.antecedente_id=i.antecedente_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''antecedentes_medicos_familiares'',COALESCE(i.antecedente_id,d.antecedente_id),
        CASE WHEN i.antecedente_id IS NULL THEN ''DELETE'' WHEN d.antecedente_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.antecedente_id IS NOT NULL THEN (SELECT d.antecedente_id, d.paciente_id, d.parentesco, d.enfermedad, d.observaciones, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.antecedente_id, v.paciente_id, v.parentesco, v.enfermedad, v.observaciones, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.antecedentes_medicos_familiares AS v WHERE v.antecedente_id=i.antecedente_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.antecedente_id=i.antecedente_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_aseguradoras_control ON dbo.aseguradoras
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_aseguradoras_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.aseguradora_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.aseguradora_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.aseguradora_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.aseguradora_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.aseguradoras AS v JOIN inserted AS i ON i.aseguradora_id=v.aseguradora_id
    LEFT JOIN deleted AS d ON d.aseguradora_id=i.aseguradora_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''aseguradoras'',COALESCE(i.aseguradora_id,d.aseguradora_id),
        CASE WHEN i.aseguradora_id IS NULL THEN ''DELETE'' WHEN d.aseguradora_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.aseguradora_id IS NOT NULL THEN (SELECT d.aseguradora_id, d.nombre_aseguradora, d.telefono, d.correo, d.sitio_web, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.aseguradora_id, v.nombre_aseguradora, v.telefono, v.correo, v.sitio_web, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.aseguradoras AS v WHERE v.aseguradora_id=i.aseguradora_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.aseguradora_id=i.aseguradora_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_polizas_seguro_control ON dbo.polizas_seguro
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_polizas_seguro_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.poliza_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.poliza_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.poliza_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.poliza_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.polizas_seguro AS v JOIN inserted AS i ON i.poliza_id=v.poliza_id
    LEFT JOIN deleted AS d ON d.poliza_id=i.poliza_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''polizas_seguro'',COALESCE(i.poliza_id,d.poliza_id),
        CASE WHEN i.poliza_id IS NULL THEN ''DELETE'' WHEN d.poliza_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.poliza_id IS NOT NULL THEN (SELECT d.poliza_id, d.aseguradora_id, d.numero_poliza, d.tipo_cobertura, d.fecha_inicio, d.fecha_vencimiento, d.monto_cobertura, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.poliza_id, v.aseguradora_id, v.numero_poliza, v.tipo_cobertura, v.fecha_inicio, v.fecha_vencimiento, v.monto_cobertura, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.polizas_seguro AS v WHERE v.poliza_id=i.poliza_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.poliza_id=i.poliza_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_pacientes_seguros_control ON dbo.pacientes_seguros
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_pacientes_seguros_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.pacientes_seguros_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.pacientes_seguros_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.pacientes_seguros_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.pacientes_seguros_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.pacientes_seguros AS v JOIN inserted AS i ON i.pacientes_seguros_id=v.pacientes_seguros_id
    LEFT JOIN deleted AS d ON d.pacientes_seguros_id=i.pacientes_seguros_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''pacientes_seguros'',COALESCE(i.pacientes_seguros_id,d.pacientes_seguros_id),
        CASE WHEN i.pacientes_seguros_id IS NULL THEN ''DELETE'' WHEN d.pacientes_seguros_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.pacientes_seguros_id IS NOT NULL THEN (SELECT d.pacientes_seguros_id, d.paciente_id, d.poliza_id, d.es_titular, d.parentesco, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.pacientes_seguros_id, v.paciente_id, v.poliza_id, v.es_titular, v.parentesco, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.pacientes_seguros AS v WHERE v.pacientes_seguros_id=i.pacientes_seguros_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.pacientes_seguros_id=i.pacientes_seguros_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_discapacidades_control ON dbo.discapacidades
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_discapacidades_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.discapacidad_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.discapacidad_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.discapacidad_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.discapacidad_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.discapacidades AS v JOIN inserted AS i ON i.discapacidad_id=v.discapacidad_id
    LEFT JOIN deleted AS d ON d.discapacidad_id=i.discapacidad_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''discapacidades'',COALESCE(i.discapacidad_id,d.discapacidad_id),
        CASE WHEN i.discapacidad_id IS NULL THEN ''DELETE'' WHEN d.discapacidad_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.discapacidad_id IS NOT NULL THEN (SELECT d.discapacidad_id, d.nombre, d.descripcion, d.tipo_discapacidad, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.discapacidad_id, v.nombre, v.descripcion, v.tipo_discapacidad, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.discapacidades AS v WHERE v.discapacidad_id=i.discapacidad_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.discapacidad_id=i.discapacidad_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_pacientes_discapacidades_control ON dbo.pacientes_discapacidades
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_pacientes_discapacidades_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.pacientes_discapacidades_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.pacientes_discapacidades_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.pacientes_discapacidades_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.pacientes_discapacidades_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.pacientes_discapacidades AS v JOIN inserted AS i ON i.pacientes_discapacidades_id=v.pacientes_discapacidades_id
    LEFT JOIN deleted AS d ON d.pacientes_discapacidades_id=i.pacientes_discapacidades_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''pacientes_discapacidades'',COALESCE(i.pacientes_discapacidades_id,d.pacientes_discapacidades_id),
        CASE WHEN i.pacientes_discapacidades_id IS NULL THEN ''DELETE'' WHEN d.pacientes_discapacidades_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.pacientes_discapacidades_id IS NOT NULL THEN (SELECT d.pacientes_discapacidades_id, d.paciente_id, d.discapacidad_id, d.grado, d.observaciones, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.pacientes_discapacidades_id, v.paciente_id, v.discapacidad_id, v.grado, v.observaciones, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.pacientes_discapacidades AS v WHERE v.pacientes_discapacidades_id=i.pacientes_discapacidades_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.pacientes_discapacidades_id=i.pacientes_discapacidades_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tutores_responsables_control ON dbo.tutores_responsables
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tutores_responsables_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tutor_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tutor_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tutor_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tutor_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tutores_responsables AS v JOIN inserted AS i ON i.tutor_id=v.tutor_id
    LEFT JOIN deleted AS d ON d.tutor_id=i.tutor_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tutores_responsables'',COALESCE(i.tutor_id,d.tutor_id),
        CASE WHEN i.tutor_id IS NULL THEN ''DELETE'' WHEN d.tutor_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tutor_id IS NOT NULL THEN (SELECT d.tutor_id, d.paciente_id, d.nombre, d.parentesco, d.telefono, d.numero_identificacion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tutor_id, v.paciente_id, v.nombre, v.parentesco, v.telefono, v.numero_identificacion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tutores_responsables AS v WHERE v.tutor_id=i.tutor_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tutor_id=i.tutor_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_cita_control ON dbo.tipos_cita
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_cita_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_cita_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_cita_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_cita_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_cita_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_cita AS v JOIN inserted AS i ON i.tipo_cita_id=v.tipo_cita_id
    LEFT JOIN deleted AS d ON d.tipo_cita_id=i.tipo_cita_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_cita'',COALESCE(i.tipo_cita_id,d.tipo_cita_id),
        CASE WHEN i.tipo_cita_id IS NULL THEN ''DELETE'' WHEN d.tipo_cita_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_cita_id IS NOT NULL THEN (SELECT d.tipo_cita_id, d.nombre, d.duracion_minutos, d.requiere_confirmacion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_cita_id, v.nombre, v.duracion_minutos, v.requiere_confirmacion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_cita AS v WHERE v.tipo_cita_id=i.tipo_cita_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_cita_id=i.tipo_cita_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_estatus_citas_control ON dbo.estatus_citas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_estatus_citas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.citas AS a WITH (UPDLOCK,HOLDLOCK)
JOIN dbo.estatus_citas AS ea WITH (UPDLOCK,HOLDLOCK) ON ea.estatus_cita_id=a.estatus_cita_id
JOIN dbo.citas AS b WITH (UPDLOCK,HOLDLOCK) ON a.cita_id<b.cita_id
JOIN dbo.estatus_citas AS eb WITH (UPDLOCK,HOLDLOCK) ON eb.estatus_cita_id=b.estatus_cita_id
WHERE (a.activo=1 AND b.activo=1 AND ea.bloquea_agenda=1 AND eb.bloquea_agenda=1
AND (a.doctor_id=b.doctor_id OR (a.consultorio_id IS NOT NULL AND a.consultorio_id=b.consultorio_id))
AND a.fecha_hora<b.fecha_hora_fin AND b.fecha_hora<a.fecha_hora_fin) AND (ea.estatus_cita_id IN (SELECT estatus_cita_id FROM inserted UNION SELECT estatus_cita_id FROM deleted) OR eb.estatus_cita_id IN (SELECT estatus_cita_id FROM inserted UNION SELECT estatus_cita_id FROM deleted))) THROW 51128,N''El doctor o consultorio ya tiene una cita en ese intervalo.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.estatus_cita_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.estatus_cita_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.estatus_cita_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.estatus_cita_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.estatus_citas AS v JOIN inserted AS i ON i.estatus_cita_id=v.estatus_cita_id
    LEFT JOIN deleted AS d ON d.estatus_cita_id=i.estatus_cita_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''estatus_citas'',COALESCE(i.estatus_cita_id,d.estatus_cita_id),
        CASE WHEN i.estatus_cita_id IS NULL THEN ''DELETE'' WHEN d.estatus_cita_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.estatus_cita_id IS NOT NULL THEN (SELECT d.estatus_cita_id, d.nombre, d.descripcion, d.color_hex, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo, d.bloquea_agenda FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.estatus_cita_id, v.nombre, v.descripcion, v.color_hex, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo, v.bloquea_agenda FROM dbo.estatus_citas AS v WHERE v.estatus_cita_id=i.estatus_cita_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.estatus_cita_id=i.estatus_cita_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_citas_control ON dbo.citas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_citas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    UPDATE c SET duracion_minutos=t.duracion_minutos FROM dbo.citas AS c JOIN inserted AS i ON i.cita_id=c.cita_id JOIN dbo.tipos_cita AS t ON t.tipo_cita_id=c.tipo_cita_id WHERE c.duracion_minutos IS NULL;
    IF EXISTS (SELECT 1 FROM dbo.citas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultorios AS s WITH (UPDLOCK,HOLDLOCK) ON s.consultorio_id=c.consultorio_id JOIN dbo.v_areas_hospital AS a WITH (UPDLOCK,HOLDLOCK) ON a.area_id=s.area_id WHERE (c.hospital_id<>a.hospital_id) AND (c.cita_id IN (SELECT cita_id FROM inserted UNION SELECT cita_id FROM deleted))) THROW 51103,N''El consultorio debe pertenecer al hospital de la cita.'',1;
IF EXISTS (SELECT 1 FROM dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.citas AS a WITH (UPDLOCK,HOLDLOCK) ON a.cita_id=c.cita_id WHERE (c.paciente_id<>a.paciente_id OR c.doctor_id<>a.doctor_id OR ISNULL(c.consultorio_id,-1)<>ISNULL(a.consultorio_id,-1)) AND (a.cita_id IN (SELECT cita_id FROM inserted UNION SELECT cita_id FROM deleted))) THROW 51104,N''La consulta debe coincidir con el paciente, doctor y consultorio de su cita.'',1;
IF EXISTS (SELECT 1 FROM dbo.citas AS a WITH (UPDLOCK,HOLDLOCK)
JOIN dbo.estatus_citas AS ea WITH (UPDLOCK,HOLDLOCK) ON ea.estatus_cita_id=a.estatus_cita_id
JOIN dbo.citas AS b WITH (UPDLOCK,HOLDLOCK) ON a.cita_id<b.cita_id
JOIN dbo.estatus_citas AS eb WITH (UPDLOCK,HOLDLOCK) ON eb.estatus_cita_id=b.estatus_cita_id
WHERE (a.activo=1 AND b.activo=1 AND ea.bloquea_agenda=1 AND eb.bloquea_agenda=1
AND (a.doctor_id=b.doctor_id OR (a.consultorio_id IS NOT NULL AND a.consultorio_id=b.consultorio_id))
AND a.fecha_hora<b.fecha_hora_fin AND b.fecha_hora<a.fecha_hora_fin) AND (a.cita_id IN (SELECT cita_id FROM inserted UNION SELECT cita_id FROM deleted) OR b.cita_id IN (SELECT cita_id FROM inserted UNION SELECT cita_id FROM deleted))) THROW 51128,N''El doctor o consultorio ya tiene una cita en ese intervalo.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.cita_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.cita_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.cita_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.cita_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.citas AS v JOIN inserted AS i ON i.cita_id=v.cita_id
    LEFT JOIN deleted AS d ON d.cita_id=i.cita_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''citas'',COALESCE(i.cita_id,d.cita_id),
        CASE WHEN i.cita_id IS NULL THEN ''DELETE'' WHEN d.cita_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.cita_id IS NOT NULL THEN (SELECT d.cita_id, d.hospital_id, d.paciente_id, d.doctor_id, d.consultorio_id, d.tipo_cita_id, d.estatus_cita_id, d.fecha_hora, d.motivo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo, d.duracion_minutos, d.fecha_hora_fin FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.cita_id, v.hospital_id, v.paciente_id, v.doctor_id, v.consultorio_id, v.tipo_cita_id, v.estatus_cita_id, v.fecha_hora, v.motivo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo, v.duracion_minutos, v.fecha_hora_fin FROM dbo.citas AS v WHERE v.cita_id=i.cita_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.cita_id=i.cita_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_motivos_consulta_control ON dbo.motivos_consulta
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_motivos_consulta_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.motivo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.motivo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.motivo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.motivo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.motivos_consulta AS v JOIN inserted AS i ON i.motivo_id=v.motivo_id
    LEFT JOIN deleted AS d ON d.motivo_id=i.motivo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''motivos_consulta'',COALESCE(i.motivo_id,d.motivo_id),
        CASE WHEN i.motivo_id IS NULL THEN ''DELETE'' WHEN d.motivo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.motivo_id IS NOT NULL THEN (SELECT d.motivo_id, d.nombre, d.categoria, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.motivo_id, v.nombre, v.categoria, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.motivos_consulta AS v WHERE v.motivo_id=i.motivo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.motivo_id=i.motivo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_catalogo_cie10_control ON dbo.catalogo_cie10
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_catalogo_cie10_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.cie10_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.cie10_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.cie10_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.cie10_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.catalogo_cie10 AS v JOIN inserted AS i ON i.cie10_id=v.cie10_id
    LEFT JOIN deleted AS d ON d.cie10_id=i.cie10_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''catalogo_cie10'',COALESCE(i.cie10_id,d.cie10_id),
        CASE WHEN i.cie10_id IS NULL THEN ''DELETE'' WHEN d.cie10_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.cie10_id IS NOT NULL THEN (SELECT d.cie10_id, d.codigo, d.descripcion, d.categoria, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.cie10_id, v.codigo, v.descripcion, v.categoria, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.catalogo_cie10 AS v WHERE v.cie10_id=i.cie10_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.cie10_id=i.cie10_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_consultas_control ON dbo.consultas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_consultas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.citas AS a WITH (UPDLOCK,HOLDLOCK) ON a.cita_id=c.cita_id WHERE (c.paciente_id<>a.paciente_id OR c.doctor_id<>a.doctor_id OR ISNULL(c.consultorio_id,-1)<>ISNULL(a.consultorio_id,-1)) AND (c.consulta_id IN (SELECT consulta_id FROM inserted UNION SELECT consulta_id FROM deleted))) THROW 51104,N''La consulta debe coincidir con el paciente, doctor y consultorio de su cita.'',1;
IF EXISTS (SELECT 1 FROM dbo.notas_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (c.consulta_id IN (SELECT consulta_id FROM inserted UNION SELECT consulta_id FROM deleted))) THROW 51105,N''El paciente de notas_medicas debe coincidir con el de la consulta.'',1;
IF EXISTS (SELECT 1 FROM dbo.procedimientos_medicos AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (c.consulta_id IN (SELECT consulta_id FROM inserted UNION SELECT consulta_id FROM deleted))) THROW 51106,N''El paciente de procedimientos_medicos debe coincidir con el de la consulta.'',1;
IF EXISTS (SELECT 1 FROM dbo.recetas_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (c.consulta_id IN (SELECT consulta_id FROM inserted UNION SELECT consulta_id FROM deleted))) THROW 51107,N''El paciente de recetas_medicas debe coincidir con el de la consulta.'',1;
IF EXISTS (SELECT 1 FROM dbo.ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (c.consulta_id IN (SELECT consulta_id FROM inserted UNION SELECT consulta_id FROM deleted))) THROW 51108,N''El paciente de ordenes_medicas debe coincidir con el de la consulta.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.consulta_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.consulta_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.consulta_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.consulta_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.consultas AS v JOIN inserted AS i ON i.consulta_id=v.consulta_id
    LEFT JOIN deleted AS d ON d.consulta_id=i.consulta_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''consultas'',COALESCE(i.consulta_id,d.consulta_id),
        CASE WHEN i.consulta_id IS NULL THEN ''DELETE'' WHEN d.consulta_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.consulta_id IS NOT NULL THEN (SELECT d.consulta_id, d.cita_id, d.paciente_id, d.doctor_id, d.consultorio_id, d.motivo_id, d.fecha_hora, d.resumen, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.consulta_id, v.cita_id, v.paciente_id, v.doctor_id, v.consultorio_id, v.motivo_id, v.fecha_hora, v.resumen, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.consultas AS v WHERE v.consulta_id=i.consulta_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.consulta_id=i.consulta_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_diagnosticos_control ON dbo.diagnosticos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_diagnosticos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.diagnostico_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.diagnostico_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.diagnostico_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.diagnostico_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.diagnosticos AS v JOIN inserted AS i ON i.diagnostico_id=v.diagnostico_id
    LEFT JOIN deleted AS d ON d.diagnostico_id=i.diagnostico_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''diagnosticos'',COALESCE(i.diagnostico_id,d.diagnostico_id),
        CASE WHEN i.diagnostico_id IS NULL THEN ''DELETE'' WHEN d.diagnostico_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.diagnostico_id IS NOT NULL THEN (SELECT d.diagnostico_id, d.consulta_id, d.cie10_id, d.tipo_diagnostico, d.observaciones, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.diagnostico_id, v.consulta_id, v.cie10_id, v.tipo_diagnostico, v.observaciones, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.diagnosticos AS v WHERE v.diagnostico_id=i.diagnostico_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.diagnostico_id=i.diagnostico_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_signos_vitales_control ON dbo.signos_vitales
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_signos_vitales_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.signo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.signo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.signo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.signo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.signos_vitales AS v JOIN inserted AS i ON i.signo_id=v.signo_id
    LEFT JOIN deleted AS d ON d.signo_id=i.signo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''signos_vitales'',COALESCE(i.signo_id,d.signo_id),
        CASE WHEN i.signo_id IS NULL THEN ''DELETE'' WHEN d.signo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.signo_id IS NOT NULL THEN (SELECT d.signo_id, d.consulta_id, d.temperatura, d.presion_arterial, d.frecuencia_cardiaca, d.frecuencia_respiratoria, d.saturacion_oxigeno, d.peso, d.talla, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.signo_id, v.consulta_id, v.temperatura, v.presion_arterial, v.frecuencia_cardiaca, v.frecuencia_respiratoria, v.saturacion_oxigeno, v.peso, v.talla, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.signos_vitales AS v WHERE v.signo_id=i.signo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.signo_id=i.signo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_notas_medicas_control ON dbo.notas_medicas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_notas_medicas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.notas_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (d.nota_id IN (SELECT nota_id FROM inserted UNION SELECT nota_id FROM deleted))) THROW 51105,N''El paciente de notas_medicas debe coincidir con el de la consulta.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.nota_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.nota_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.nota_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.nota_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.notas_medicas AS v JOIN inserted AS i ON i.nota_id=v.nota_id
    LEFT JOIN deleted AS d ON d.nota_id=i.nota_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''notas_medicas'',COALESCE(i.nota_id,d.nota_id),
        CASE WHEN i.nota_id IS NULL THEN ''DELETE'' WHEN d.nota_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.nota_id IS NOT NULL THEN (SELECT d.nota_id, d.consulta_id, d.paciente_id, d.doctor_id, d.fecha_hora, d.tipo_nota, d.contenido, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.nota_id, v.consulta_id, v.paciente_id, v.doctor_id, v.fecha_hora, v.tipo_nota, v.contenido, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.notas_medicas AS v WHERE v.nota_id=i.nota_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.nota_id=i.nota_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_expedientes_clinicos_control ON dbo.expedientes_clinicos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_expedientes_clinicos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) JOIN dbo.expedientes_clinicos AS e WITH (UPDLOCK,HOLDLOCK) ON e.expediente_id=a.expediente_id WHERE (a.paciente_id<>e.paciente_id OR a.hospital_id<>e.hospital_id) AND (e.expediente_id IN (SELECT expediente_id FROM inserted UNION SELECT expediente_id FROM deleted))) THROW 51109,N''La admision debe coincidir con el paciente y hospital del expediente.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.expediente_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.expediente_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.expediente_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.expediente_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.expedientes_clinicos AS v JOIN inserted AS i ON i.expediente_id=v.expediente_id
    LEFT JOIN deleted AS d ON d.expediente_id=i.expediente_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''expedientes_clinicos'',COALESCE(i.expediente_id,d.expediente_id),
        CASE WHEN i.expediente_id IS NULL THEN ''DELETE'' WHEN d.expediente_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.expediente_id IS NOT NULL THEN (SELECT d.expediente_id, d.paciente_id, d.hospital_id, d.numero_expediente, d.fecha_apertura, d.observaciones_generales, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.expediente_id, v.paciente_id, v.hospital_id, v.numero_expediente, v.fecha_apertura, v.observaciones_generales, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.expedientes_clinicos AS v WHERE v.expediente_id=i.expediente_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.expediente_id=i.expediente_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_admisiones_control ON dbo.admisiones
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_admisiones_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) JOIN dbo.expedientes_clinicos AS e WITH (UPDLOCK,HOLDLOCK) ON e.expediente_id=a.expediente_id WHERE (a.paciente_id<>e.paciente_id OR a.hospital_id<>e.hospital_id) AND (a.admision_id IN (SELECT admision_id FROM inserted UNION SELECT admision_id FROM deleted))) THROW 51109,N''La admision debe coincidir con el paciente y hospital del expediente.'',1;
IF EXISTS (SELECT 1 FROM dbo.altas_medicas AS a WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS d WITH (UPDLOCK,HOLDLOCK) ON d.admision_id=a.admision_id WHERE (a.fecha_alta<d.fecha_admision) AND (d.admision_id IN (SELECT admision_id FROM inserted UNION SELECT admision_id FROM deleted))) THROW 51110,N''El alta no puede ser anterior a la admision.'',1;
IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE (a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) AND (a.admision_id IN (SELECT admision_id FROM inserted UNION SELECT admision_id FROM deleted))) THROW 51111,N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'',1;
IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE (c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) AND (a.admision_id IN (SELECT admision_id FROM inserted UNION SELECT admision_id FROM deleted))) THROW 51112,N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'',1;
IF EXISTS (SELECT 1 FROM dbo.cuentas_pacientes AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=c.admision_id WHERE (c.paciente_id<>a.paciente_id OR c.hospital_id<>a.hospital_id) AND (a.admision_id IN (SELECT admision_id FROM inserted UNION SELECT admision_id FROM deleted))) THROW 51115,N''La cuenta debe coincidir con el paciente y hospital de su admision.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.admision_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.admision_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.admision_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.admision_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.admisiones AS v JOIN inserted AS i ON i.admision_id=v.admision_id
    LEFT JOIN deleted AS d ON d.admision_id=i.admision_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''admisiones'',COALESCE(i.admision_id,d.admision_id),
        CASE WHEN i.admision_id IS NULL THEN ''DELETE'' WHEN d.admision_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.admision_id IS NOT NULL THEN (SELECT d.admision_id, d.expediente_id, d.hospital_id, d.paciente_id, d.tipo_admision, d.fecha_admision, d.doctor_id, d.motivo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.admision_id, v.expediente_id, v.hospital_id, v.paciente_id, v.tipo_admision, v.fecha_admision, v.doctor_id, v.motivo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.admisiones AS v WHERE v.admision_id=i.admision_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.admision_id=i.admision_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_alta_control ON dbo.tipos_alta
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_alta_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_alta_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_alta_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_alta_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_alta_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_alta AS v JOIN inserted AS i ON i.tipo_alta_id=v.tipo_alta_id
    LEFT JOIN deleted AS d ON d.tipo_alta_id=i.tipo_alta_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_alta'',COALESCE(i.tipo_alta_id,d.tipo_alta_id),
        CASE WHEN i.tipo_alta_id IS NULL THEN ''DELETE'' WHEN d.tipo_alta_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_alta_id IS NOT NULL THEN (SELECT d.tipo_alta_id, d.nombre, d.descripcion, d.requiere_seguimiento, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_alta_id, v.nombre, v.descripcion, v.requiere_seguimiento, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_alta AS v WHERE v.tipo_alta_id=i.tipo_alta_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_alta_id=i.tipo_alta_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_altas_medicas_control ON dbo.altas_medicas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_altas_medicas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.altas_medicas AS a WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS d WITH (UPDLOCK,HOLDLOCK) ON d.admision_id=a.admision_id WHERE (a.fecha_alta<d.fecha_admision) AND (a.alta_id IN (SELECT alta_id FROM inserted UNION SELECT alta_id FROM deleted))) THROW 51110,N''El alta no puede ser anterior a la admision.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.alta_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.alta_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.alta_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.alta_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.altas_medicas AS v JOIN inserted AS i ON i.alta_id=v.alta_id
    LEFT JOIN deleted AS d ON d.alta_id=i.alta_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''altas_medicas'',COALESCE(i.alta_id,d.alta_id),
        CASE WHEN i.alta_id IS NULL THEN ''DELETE'' WHEN d.alta_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.alta_id IS NOT NULL THEN (SELECT d.alta_id, d.admision_id, d.tipo_alta_id, d.fecha_alta, d.doctor_id, d.resumen_clinico, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.alta_id, v.admision_id, v.tipo_alta_id, v.fecha_alta, v.doctor_id, v.resumen_clinico, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.altas_medicas AS v WHERE v.alta_id=i.alta_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.alta_id=i.alta_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_hospitalizaciones_control ON dbo.hospitalizaciones
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_hospitalizaciones_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.camas AS c WITH (UPDLOCK,HOLDLOCK) ON c.cama_id=h.cama_id JOIN dbo.habitaciones AS r WITH (UPDLOCK,HOLDLOCK) ON r.habitacion_id=c.habitacion_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=r.area_id WHERE (a.hospital_id<>v.hospital_id OR h.fecha_ingreso<a.fecha_admision OR (h.activo=1 AND h.fecha_egreso IS NULL AND (c.estatus_cama=''mantenimiento'' OR c.activo=0))) AND (h.hospitalizacion_id IN (SELECT hospitalizacion_id FROM inserted UNION SELECT hospitalizacion_id FROM deleted))) THROW 51111,N''La cama debe corresponder al hospital, estar habilitada y el ingreso no puede preceder a la admision.'',1;
IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE (c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) AND (h.hospitalizacion_id IN (SELECT hospitalizacion_id FROM inserted UNION SELECT hospitalizacion_id FROM deleted))) THROW 51112,N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'',1;
IF EXISTS (SELECT 1 FROM dbo.hospitalizaciones AS a WITH (UPDLOCK,HOLDLOCK)
JOIN dbo.hospitalizaciones AS b WITH (UPDLOCK,HOLDLOCK) ON a.hospitalizacion_id<b.hospitalizacion_id AND a.cama_id=b.cama_id
WHERE (a.activo=1 AND b.activo=1
AND a.fecha_ingreso<COALESCE(b.fecha_egreso,CONVERT(DATETIME2,''9999-12-31 23:59:59.9999999''))
AND b.fecha_ingreso<COALESCE(a.fecha_egreso,CONVERT(DATETIME2,''9999-12-31 23:59:59.9999999''))) AND (a.hospitalizacion_id IN (SELECT hospitalizacion_id FROM inserted UNION SELECT hospitalizacion_id FROM deleted) OR b.hospitalizacion_id IN (SELECT hospitalizacion_id FROM inserted UNION SELECT hospitalizacion_id FROM deleted))) THROW 51129,N''La cama ya esta asignada en ese intervalo.'',1;
    UPDATE c WITH (UPDLOCK) SET estatus_cama=x.nuevo
FROM dbo.camas AS c CROSS APPLY (
SELECT CASE WHEN EXISTS(SELECT 1 FROM dbo.hospitalizaciones AS h WITH (HOLDLOCK) WHERE h.cama_id=c.cama_id AND h.activo=1 AND h.fecha_egreso IS NULL) THEN ''ocupada'' WHEN c.estatus_cama=''ocupada'' THEN ''disponible'' ELSE c.estatus_cama END AS nuevo
) AS x WHERE c.estatus_cama<>x.nuevo AND (c.cama_id IN (SELECT cama_id FROM inserted UNION SELECT cama_id FROM deleted));
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.hospitalizacion_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.hospitalizacion_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.hospitalizacion_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.hospitalizacion_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.hospitalizaciones AS v JOIN inserted AS i ON i.hospitalizacion_id=v.hospitalizacion_id
    LEFT JOIN deleted AS d ON d.hospitalizacion_id=i.hospitalizacion_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''hospitalizaciones'',COALESCE(i.hospitalizacion_id,d.hospitalizacion_id),
        CASE WHEN i.hospitalizacion_id IS NULL THEN ''DELETE'' WHEN d.hospitalizacion_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.hospitalizacion_id IS NOT NULL THEN (SELECT d.hospitalizacion_id, d.admision_id, d.cama_id, d.doctor_id, d.fecha_ingreso, d.fecha_egreso, d.diagnostico_ingreso, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.hospitalizacion_id, v.admision_id, v.cama_id, v.doctor_id, v.fecha_ingreso, v.fecha_egreso, v.diagnostico_ingreso, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.hospitalizaciones AS v WHERE v.hospitalizacion_id=i.hospitalizacion_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.hospitalizacion_id=i.hospitalizacion_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_cirugia_control ON dbo.tipos_cirugia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_cirugia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_cirugia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_cirugia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_cirugia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_cirugia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_cirugia AS v JOIN inserted AS i ON i.tipo_cirugia_id=v.tipo_cirugia_id
    LEFT JOIN deleted AS d ON d.tipo_cirugia_id=i.tipo_cirugia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_cirugia'',COALESCE(i.tipo_cirugia_id,d.tipo_cirugia_id),
        CASE WHEN i.tipo_cirugia_id IS NULL THEN ''DELETE'' WHEN d.tipo_cirugia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_cirugia_id IS NOT NULL THEN (SELECT d.tipo_cirugia_id, d.nombre, d.duracion_estimada_min, d.riesgo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_cirugia_id, v.nombre, v.duracion_estimada_min, v.riesgo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_cirugia AS v WHERE v.tipo_cirugia_id=i.tipo_cirugia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_cirugia_id=i.tipo_cirugia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_cirugias_control ON dbo.cirugias
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_cirugias_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.cirugias AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.hospitalizaciones AS h WITH (UPDLOCK,HOLDLOCK) ON h.hospitalizacion_id=c.hospitalizacion_id JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=h.admision_id JOIN dbo.quirofanos AS q WITH (UPDLOCK,HOLDLOCK) ON q.quirofano_id=c.quirofano_id JOIN dbo.v_areas_hospital AS v WITH (UPDLOCK,HOLDLOCK) ON v.area_id=q.area_id WHERE (c.paciente_id<>a.paciente_id OR a.hospital_id<>v.hospital_id) AND (c.cirugia_id IN (SELECT cirugia_id FROM inserted UNION SELECT cirugia_id FROM deleted))) THROW 51112,N''La cirugia debe corresponder al paciente y hospital de la hospitalizacion.'',1;
IF EXISTS (SELECT 1 FROM dbo.consentimientos_informados AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cirugias AS p WITH (UPDLOCK,HOLDLOCK) ON p.cirugia_id=c.cirugia_id WHERE (c.paciente_id<>p.paciente_id) AND (p.cirugia_id IN (SELECT cirugia_id FROM inserted UNION SELECT cirugia_id FROM deleted))) THROW 51113,N''El consentimiento debe corresponder al paciente de su cirugia o procedimiento.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.cirugia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.cirugia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.cirugia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.cirugia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.cirugias AS v JOIN inserted AS i ON i.cirugia_id=v.cirugia_id
    LEFT JOIN deleted AS d ON d.cirugia_id=i.cirugia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''cirugias'',COALESCE(i.cirugia_id,d.cirugia_id),
        CASE WHEN i.cirugia_id IS NULL THEN ''DELETE'' WHEN d.cirugia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.cirugia_id IS NOT NULL THEN (SELECT d.cirugia_id, d.hospitalizacion_id, d.paciente_id, d.quirofano_id, d.tipo_cirugia_id, d.doctor_id, d.fecha_hora_inicio, d.fecha_hora_fin, d.resultado, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.cirugia_id, v.hospitalizacion_id, v.paciente_id, v.quirofano_id, v.tipo_cirugia_id, v.doctor_id, v.fecha_hora_inicio, v.fecha_hora_fin, v.resultado, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.cirugias AS v WHERE v.cirugia_id=i.cirugia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.cirugia_id=i.cirugia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_procedimientos_medicos_control ON dbo.procedimientos_medicos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_procedimientos_medicos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.procedimientos_medicos AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (d.procedimiento_id IN (SELECT procedimiento_id FROM inserted UNION SELECT procedimiento_id FROM deleted))) THROW 51106,N''El paciente de procedimientos_medicos debe coincidir con el de la consulta.'',1;
IF EXISTS (SELECT 1 FROM dbo.consentimientos_informados AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.procedimientos_medicos AS p WITH (UPDLOCK,HOLDLOCK) ON p.procedimiento_id=c.procedimiento_id WHERE (c.paciente_id<>p.paciente_id) AND (p.procedimiento_id IN (SELECT procedimiento_id FROM inserted UNION SELECT procedimiento_id FROM deleted))) THROW 51114,N''El consentimiento debe corresponder al paciente de su cirugia o procedimiento.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.procedimientos_medicos AS r WITH (UPDLOCK,HOLDLOCK) ON r.procedimiento_id=d.procedimiento_id WHERE (o.tipo_orden<>''procedimiento'' OR o.paciente_id<>r.paciente_id) AND (r.procedimiento_id IN (SELECT procedimiento_id FROM inserted UNION SELECT procedimiento_id FROM deleted))) THROW 51123,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.procedimiento_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.procedimiento_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.procedimiento_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.procedimiento_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.procedimientos_medicos AS v JOIN inserted AS i ON i.procedimiento_id=v.procedimiento_id
    LEFT JOIN deleted AS d ON d.procedimiento_id=i.procedimiento_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''procedimientos_medicos'',COALESCE(i.procedimiento_id,d.procedimiento_id),
        CASE WHEN i.procedimiento_id IS NULL THEN ''DELETE'' WHEN d.procedimiento_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.procedimiento_id IS NOT NULL THEN (SELECT d.procedimiento_id, d.paciente_id, d.doctor_id, d.consulta_id, d.nombre_procedimiento, d.fecha_hora, d.observaciones, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.procedimiento_id, v.paciente_id, v.doctor_id, v.consulta_id, v.nombre_procedimiento, v.fecha_hora, v.observaciones, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.procedimientos_medicos AS v WHERE v.procedimiento_id=i.procedimiento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.procedimiento_id=i.procedimiento_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_consentimientos_informados_control ON dbo.consentimientos_informados
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_consentimientos_informados_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.consentimientos_informados AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cirugias AS p WITH (UPDLOCK,HOLDLOCK) ON p.cirugia_id=c.cirugia_id WHERE (c.paciente_id<>p.paciente_id) AND (c.consentimiento_id IN (SELECT consentimiento_id FROM inserted UNION SELECT consentimiento_id FROM deleted))) THROW 51113,N''El consentimiento debe corresponder al paciente de su cirugia o procedimiento.'',1;
IF EXISTS (SELECT 1 FROM dbo.consentimientos_informados AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.procedimientos_medicos AS p WITH (UPDLOCK,HOLDLOCK) ON p.procedimiento_id=c.procedimiento_id WHERE (c.paciente_id<>p.paciente_id) AND (c.consentimiento_id IN (SELECT consentimiento_id FROM inserted UNION SELECT consentimiento_id FROM deleted))) THROW 51114,N''El consentimiento debe corresponder al paciente de su cirugia o procedimiento.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.consentimiento_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.consentimiento_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.consentimiento_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.consentimiento_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.consentimientos_informados AS v JOIN inserted AS i ON i.consentimiento_id=v.consentimiento_id
    LEFT JOIN deleted AS d ON d.consentimiento_id=i.consentimiento_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''consentimientos_informados'',COALESCE(i.consentimiento_id,d.consentimiento_id),
        CASE WHEN i.consentimiento_id IS NULL THEN ''DELETE'' WHEN d.consentimiento_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.consentimiento_id IS NOT NULL THEN (SELECT d.consentimiento_id, d.paciente_id, d.cirugia_id, d.procedimiento_id, d.tipo_consentimiento, d.fecha_firma, d.firmado_por, d.archivo_url, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.consentimiento_id, v.paciente_id, v.cirugia_id, v.procedimiento_id, v.tipo_consentimiento, v.fecha_firma, v.firmado_por, v.archivo_url, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.consentimientos_informados AS v WHERE v.consentimiento_id=i.consentimiento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.consentimiento_id=i.consentimiento_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_evolucion_pacientes_control ON dbo.evolucion_pacientes
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_evolucion_pacientes_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.evolucion_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.evolucion_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.evolucion_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.evolucion_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.evolucion_pacientes AS v JOIN inserted AS i ON i.evolucion_id=v.evolucion_id
    LEFT JOIN deleted AS d ON d.evolucion_id=i.evolucion_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''evolucion_pacientes'',COALESCE(i.evolucion_id,d.evolucion_id),
        CASE WHEN i.evolucion_id IS NULL THEN ''DELETE'' WHEN d.evolucion_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.evolucion_id IS NOT NULL THEN (SELECT d.evolucion_id, d.hospitalizacion_id, d.doctor_id, d.fecha_hora, d.nota_evolucion, d.estado_paciente, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.evolucion_id, v.hospitalizacion_id, v.doctor_id, v.fecha_hora, v.nota_evolucion, v.estado_paciente, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.evolucion_pacientes AS v WHERE v.evolucion_id=i.evolucion_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.evolucion_id=i.evolucion_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_estudio_laboratorio_control ON dbo.tipos_estudio_laboratorio
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_estudio_laboratorio_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_estudio_lab_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_estudio_lab_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_estudio_lab_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_estudio_lab_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_estudio_laboratorio AS v JOIN inserted AS i ON i.tipo_estudio_lab_id=v.tipo_estudio_lab_id
    LEFT JOIN deleted AS d ON d.tipo_estudio_lab_id=i.tipo_estudio_lab_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_estudio_laboratorio'',COALESCE(i.tipo_estudio_lab_id,d.tipo_estudio_lab_id),
        CASE WHEN i.tipo_estudio_lab_id IS NULL THEN ''DELETE'' WHEN d.tipo_estudio_lab_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_estudio_lab_id IS NOT NULL THEN (SELECT d.tipo_estudio_lab_id, d.nombre, d.unidad_medida_id, d.valor_referencia, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_estudio_lab_id, v.nombre, v.unidad_medida_id, v.valor_referencia, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_estudio_laboratorio AS v WHERE v.tipo_estudio_lab_id=i.tipo_estudio_lab_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_estudio_lab_id=i.tipo_estudio_lab_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_estudios_laboratorio_control ON dbo.estudios_laboratorio
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_estudios_laboratorio_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_laboratorio AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_lab_id=d.estudio_lab_id WHERE (o.tipo_orden<>''laboratorio'' OR o.paciente_id<>r.paciente_id) AND (r.estudio_lab_id IN (SELECT estudio_lab_id FROM inserted UNION SELECT estudio_lab_id FROM deleted))) THROW 51120,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.resultados_laboratorio AS r WITH (UPDLOCK,HOLDLOCK) JOIN dbo.estudios_laboratorio AS e WITH (UPDLOCK,HOLDLOCK) ON e.estudio_lab_id=r.estudio_lab_id WHERE (r.fecha_resultado<e.fecha_solicitud) AND (e.estudio_lab_id IN (SELECT estudio_lab_id FROM inserted UNION SELECT estudio_lab_id FROM deleted))) THROW 51124,N''Un resultado no puede ser anterior a la solicitud de su estudio.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.estudio_lab_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.estudio_lab_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.estudio_lab_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.estudio_lab_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.estudios_laboratorio AS v JOIN inserted AS i ON i.estudio_lab_id=v.estudio_lab_id
    LEFT JOIN deleted AS d ON d.estudio_lab_id=i.estudio_lab_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''estudios_laboratorio'',COALESCE(i.estudio_lab_id,d.estudio_lab_id),
        CASE WHEN i.estudio_lab_id IS NULL THEN ''DELETE'' WHEN d.estudio_lab_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.estudio_lab_id IS NOT NULL THEN (SELECT d.estudio_lab_id, d.paciente_id, d.doctor_id, d.tipo_estudio_lab_id, d.fecha_solicitud, d.fecha_toma_muestra, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.estudio_lab_id, v.paciente_id, v.doctor_id, v.tipo_estudio_lab_id, v.fecha_solicitud, v.fecha_toma_muestra, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.estudios_laboratorio AS v WHERE v.estudio_lab_id=i.estudio_lab_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.estudio_lab_id=i.estudio_lab_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_resultados_laboratorio_control ON dbo.resultados_laboratorio
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_resultados_laboratorio_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.resultados_laboratorio AS r WITH (UPDLOCK,HOLDLOCK) JOIN dbo.estudios_laboratorio AS e WITH (UPDLOCK,HOLDLOCK) ON e.estudio_lab_id=r.estudio_lab_id WHERE (r.fecha_resultado<e.fecha_solicitud) AND (r.resultado_lab_id IN (SELECT resultado_lab_id FROM inserted UNION SELECT resultado_lab_id FROM deleted))) THROW 51124,N''Un resultado no puede ser anterior a la solicitud de su estudio.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.resultado_lab_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.resultado_lab_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.resultado_lab_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.resultado_lab_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.resultados_laboratorio AS v JOIN inserted AS i ON i.resultado_lab_id=v.resultado_lab_id
    LEFT JOIN deleted AS d ON d.resultado_lab_id=i.resultado_lab_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''resultados_laboratorio'',COALESCE(i.resultado_lab_id,d.resultado_lab_id),
        CASE WHEN i.resultado_lab_id IS NULL THEN ''DELETE'' WHEN d.resultado_lab_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.resultado_lab_id IS NOT NULL THEN (SELECT d.resultado_lab_id, d.estudio_lab_id, d.valor_obtenido, d.unidad_medida_id, d.interpretacion, d.fecha_resultado, d.validado_por_doctor_id, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.resultado_lab_id, v.estudio_lab_id, v.valor_obtenido, v.unidad_medida_id, v.interpretacion, v.fecha_resultado, v.validado_por_doctor_id, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.resultados_laboratorio AS v WHERE v.resultado_lab_id=i.resultado_lab_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.resultado_lab_id=i.resultado_lab_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_tipos_estudio_imagenologia_control ON dbo.tipos_estudio_imagenologia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_tipos_estudio_imagenologia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.tipo_estudio_img_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.tipo_estudio_img_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.tipo_estudio_img_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.tipo_estudio_img_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.tipos_estudio_imagenologia AS v JOIN inserted AS i ON i.tipo_estudio_img_id=v.tipo_estudio_img_id
    LEFT JOIN deleted AS d ON d.tipo_estudio_img_id=i.tipo_estudio_img_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''tipos_estudio_imagenologia'',COALESCE(i.tipo_estudio_img_id,d.tipo_estudio_img_id),
        CASE WHEN i.tipo_estudio_img_id IS NULL THEN ''DELETE'' WHEN d.tipo_estudio_img_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.tipo_estudio_img_id IS NOT NULL THEN (SELECT d.tipo_estudio_img_id, d.nombre, d.modalidad, d.requiere_contraste, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.tipo_estudio_img_id, v.nombre, v.modalidad, v.requiere_contraste, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.tipos_estudio_imagenologia AS v WHERE v.tipo_estudio_img_id=i.tipo_estudio_img_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.tipo_estudio_img_id=i.tipo_estudio_img_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_estudios_imagenologia_control ON dbo.estudios_imagenologia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_estudios_imagenologia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_imagenologia AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_img_id=d.estudio_img_id WHERE (o.tipo_orden<>''imagen'' OR o.paciente_id<>r.paciente_id) AND (r.estudio_img_id IN (SELECT estudio_img_id FROM inserted UNION SELECT estudio_img_id FROM deleted))) THROW 51121,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.resultados_imagenologia AS r WITH (UPDLOCK,HOLDLOCK) JOIN dbo.estudios_imagenologia AS e WITH (UPDLOCK,HOLDLOCK) ON e.estudio_img_id=r.estudio_img_id WHERE (r.fecha_resultado<e.fecha_solicitud) AND (e.estudio_img_id IN (SELECT estudio_img_id FROM inserted UNION SELECT estudio_img_id FROM deleted))) THROW 51125,N''Un resultado no puede ser anterior a la solicitud de su estudio.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.estudio_img_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.estudio_img_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.estudio_img_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.estudio_img_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.estudios_imagenologia AS v JOIN inserted AS i ON i.estudio_img_id=v.estudio_img_id
    LEFT JOIN deleted AS d ON d.estudio_img_id=i.estudio_img_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''estudios_imagenologia'',COALESCE(i.estudio_img_id,d.estudio_img_id),
        CASE WHEN i.estudio_img_id IS NULL THEN ''DELETE'' WHEN d.estudio_img_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.estudio_img_id IS NOT NULL THEN (SELECT d.estudio_img_id, d.paciente_id, d.doctor_id, d.tipo_estudio_img_id, d.fecha_solicitud, d.fecha_realizacion, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.estudio_img_id, v.paciente_id, v.doctor_id, v.tipo_estudio_img_id, v.fecha_solicitud, v.fecha_realizacion, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.estudios_imagenologia AS v WHERE v.estudio_img_id=i.estudio_img_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.estudio_img_id=i.estudio_img_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_resultados_imagenologia_control ON dbo.resultados_imagenologia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_resultados_imagenologia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.resultados_imagenologia AS r WITH (UPDLOCK,HOLDLOCK) JOIN dbo.estudios_imagenologia AS e WITH (UPDLOCK,HOLDLOCK) ON e.estudio_img_id=r.estudio_img_id WHERE (r.fecha_resultado<e.fecha_solicitud) AND (r.resultado_img_id IN (SELECT resultado_img_id FROM inserted UNION SELECT resultado_img_id FROM deleted))) THROW 51125,N''Un resultado no puede ser anterior a la solicitud de su estudio.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.resultado_img_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.resultado_img_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.resultado_img_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.resultado_img_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.resultados_imagenologia AS v JOIN inserted AS i ON i.resultado_img_id=v.resultado_img_id
    LEFT JOIN deleted AS d ON d.resultado_img_id=i.resultado_img_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''resultados_imagenologia'',COALESCE(i.resultado_img_id,d.resultado_img_id),
        CASE WHEN i.resultado_img_id IS NULL THEN ''DELETE'' WHEN d.resultado_img_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.resultado_img_id IS NOT NULL THEN (SELECT d.resultado_img_id, d.estudio_img_id, d.hallazgos, d.archivo_url, d.radiologo_doctor_id, d.fecha_resultado, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.resultado_img_id, v.estudio_img_id, v.hallazgos, v.archivo_url, v.radiologo_doctor_id, v.fecha_resultado, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.resultados_imagenologia AS v WHERE v.resultado_img_id=i.resultado_img_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.resultado_img_id=i.resultado_img_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_ordenes_medicas_control ON dbo.ordenes_medicas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_ordenes_medicas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (d.orden_id IN (SELECT orden_id FROM inserted UNION SELECT orden_id FROM deleted))) THROW 51108,N''El paciente de ordenes_medicas debe coincidir con el de la consulta.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_laboratorio AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_lab_id=d.estudio_lab_id WHERE (o.tipo_orden<>''laboratorio'' OR o.paciente_id<>r.paciente_id) AND (o.orden_id IN (SELECT orden_id FROM inserted UNION SELECT orden_id FROM deleted))) THROW 51120,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_imagenologia AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_img_id=d.estudio_img_id WHERE (o.tipo_orden<>''imagen'' OR o.paciente_id<>r.paciente_id) AND (o.orden_id IN (SELECT orden_id FROM inserted UNION SELECT orden_id FROM deleted))) THROW 51121,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.recetas_medicas AS r WITH (UPDLOCK,HOLDLOCK) ON r.receta_id=d.receta_id WHERE (o.tipo_orden<>''medicamento'' OR o.paciente_id<>r.paciente_id) AND (o.orden_id IN (SELECT orden_id FROM inserted UNION SELECT orden_id FROM deleted))) THROW 51122,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.procedimientos_medicos AS r WITH (UPDLOCK,HOLDLOCK) ON r.procedimiento_id=d.procedimiento_id WHERE (o.tipo_orden<>''procedimiento'' OR o.paciente_id<>r.paciente_id) AND (o.orden_id IN (SELECT orden_id FROM inserted UNION SELECT orden_id FROM deleted))) THROW 51123,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.orden_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.orden_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.orden_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.orden_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.ordenes_medicas AS v JOIN inserted AS i ON i.orden_id=v.orden_id
    LEFT JOIN deleted AS d ON d.orden_id=i.orden_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''ordenes_medicas'',COALESCE(i.orden_id,d.orden_id),
        CASE WHEN i.orden_id IS NULL THEN ''DELETE'' WHEN d.orden_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.orden_id IS NOT NULL THEN (SELECT d.orden_id, d.paciente_id, d.doctor_id, d.consulta_id, d.fecha_hora, d.tipo_orden, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.orden_id, v.paciente_id, v.doctor_id, v.consulta_id, v.fecha_hora, v.tipo_orden, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.ordenes_medicas AS v WHERE v.orden_id=i.orden_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.orden_id=i.orden_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_detalle_ordenes_medicas_control ON dbo.detalle_ordenes_medicas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_detalle_ordenes_medicas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_laboratorio AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_lab_id=d.estudio_lab_id WHERE (o.tipo_orden<>''laboratorio'' OR o.paciente_id<>r.paciente_id) AND (d.detalle_orden_id IN (SELECT detalle_orden_id FROM inserted UNION SELECT detalle_orden_id FROM deleted))) THROW 51120,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.estudios_imagenologia AS r WITH (UPDLOCK,HOLDLOCK) ON r.estudio_img_id=d.estudio_img_id WHERE (o.tipo_orden<>''imagen'' OR o.paciente_id<>r.paciente_id) AND (d.detalle_orden_id IN (SELECT detalle_orden_id FROM inserted UNION SELECT detalle_orden_id FROM deleted))) THROW 51121,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.recetas_medicas AS r WITH (UPDLOCK,HOLDLOCK) ON r.receta_id=d.receta_id WHERE (o.tipo_orden<>''medicamento'' OR o.paciente_id<>r.paciente_id) AND (d.detalle_orden_id IN (SELECT detalle_orden_id FROM inserted UNION SELECT detalle_orden_id FROM deleted))) THROW 51122,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.procedimientos_medicos AS r WITH (UPDLOCK,HOLDLOCK) ON r.procedimiento_id=d.procedimiento_id WHERE (o.tipo_orden<>''procedimiento'' OR o.paciente_id<>r.paciente_id) AND (d.detalle_orden_id IN (SELECT detalle_orden_id FROM inserted UNION SELECT detalle_orden_id FROM deleted))) THROW 51123,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.detalle_orden_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.detalle_orden_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.detalle_orden_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.detalle_orden_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.detalle_ordenes_medicas AS v JOIN inserted AS i ON i.detalle_orden_id=v.detalle_orden_id
    LEFT JOIN deleted AS d ON d.detalle_orden_id=i.detalle_orden_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''detalle_ordenes_medicas'',COALESCE(i.detalle_orden_id,d.detalle_orden_id),
        CASE WHEN i.detalle_orden_id IS NULL THEN ''DELETE'' WHEN d.detalle_orden_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.detalle_orden_id IS NOT NULL THEN (SELECT d.detalle_orden_id, d.orden_id, d.descripcion, d.cantidad, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo, d.estudio_lab_id, d.estudio_img_id, d.receta_id, d.procedimiento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.detalle_orden_id, v.orden_id, v.descripcion, v.cantidad, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo, v.estudio_lab_id, v.estudio_img_id, v.receta_id, v.procedimiento_id FROM dbo.detalle_ordenes_medicas AS v WHERE v.detalle_orden_id=i.detalle_orden_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.detalle_orden_id=i.detalle_orden_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_categorias_medicamentos_control ON dbo.categorias_medicamentos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_categorias_medicamentos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.categoria_medicamento_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.categoria_medicamento_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.categoria_medicamento_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.categoria_medicamento_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.categorias_medicamentos AS v JOIN inserted AS i ON i.categoria_medicamento_id=v.categoria_medicamento_id
    LEFT JOIN deleted AS d ON d.categoria_medicamento_id=i.categoria_medicamento_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''categorias_medicamentos'',COALESCE(i.categoria_medicamento_id,d.categoria_medicamento_id),
        CASE WHEN i.categoria_medicamento_id IS NULL THEN ''DELETE'' WHEN d.categoria_medicamento_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.categoria_medicamento_id IS NOT NULL THEN (SELECT d.categoria_medicamento_id, d.nombre, d.descripcion, d.requiere_refrigeracion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.categoria_medicamento_id, v.nombre, v.descripcion, v.requiere_refrigeracion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.categorias_medicamentos AS v WHERE v.categoria_medicamento_id=i.categoria_medicamento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.categoria_medicamento_id=i.categoria_medicamento_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_laboratorios_farmaceuticos_control ON dbo.laboratorios_farmaceuticos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_laboratorios_farmaceuticos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.laboratorio_farmaceutico_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.laboratorio_farmaceutico_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.laboratorio_farmaceutico_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.laboratorio_farmaceutico_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.laboratorios_farmaceuticos AS v JOIN inserted AS i ON i.laboratorio_farmaceutico_id=v.laboratorio_farmaceutico_id
    LEFT JOIN deleted AS d ON d.laboratorio_farmaceutico_id=i.laboratorio_farmaceutico_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''laboratorios_farmaceuticos'',COALESCE(i.laboratorio_farmaceutico_id,d.laboratorio_farmaceutico_id),
        CASE WHEN i.laboratorio_farmaceutico_id IS NULL THEN ''DELETE'' WHEN d.laboratorio_farmaceutico_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.laboratorio_farmaceutico_id IS NOT NULL THEN (SELECT d.laboratorio_farmaceutico_id, d.nombre, d.pais_id, d.telefono, d.correo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.laboratorio_farmaceutico_id, v.nombre, v.pais_id, v.telefono, v.correo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.laboratorios_farmaceuticos AS v WHERE v.laboratorio_farmaceutico_id=i.laboratorio_farmaceutico_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.laboratorio_farmaceutico_id=i.laboratorio_farmaceutico_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_medicamentos_control ON dbo.medicamentos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_medicamentos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.medicamento_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.medicamento_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.medicamento_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.medicamento_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.medicamentos AS v JOIN inserted AS i ON i.medicamento_id=v.medicamento_id
    LEFT JOIN deleted AS d ON d.medicamento_id=i.medicamento_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''medicamentos'',COALESCE(i.medicamento_id,d.medicamento_id),
        CASE WHEN i.medicamento_id IS NULL THEN ''DELETE'' WHEN d.medicamento_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.medicamento_id IS NOT NULL THEN (SELECT d.medicamento_id, d.categoria_medicamento_id, d.laboratorio_farmaceutico_id, d.nombre_comercial, d.nombre_generico, d.via_administracion, d.requiere_receta, d.controlado, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.medicamento_id, v.categoria_medicamento_id, v.laboratorio_farmaceutico_id, v.nombre_comercial, v.nombre_generico, v.via_administracion, v.requiere_receta, v.controlado, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.medicamentos AS v WHERE v.medicamento_id=i.medicamento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.medicamento_id=i.medicamento_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_presentaciones_medicamentos_control ON dbo.presentaciones_medicamentos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_presentaciones_medicamentos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.presentacion_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.presentacion_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.presentacion_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.presentacion_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.presentaciones_medicamentos AS v JOIN inserted AS i ON i.presentacion_id=v.presentacion_id
    LEFT JOIN deleted AS d ON d.presentacion_id=i.presentacion_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''presentaciones_medicamentos'',COALESCE(i.presentacion_id,d.presentacion_id),
        CASE WHEN i.presentacion_id IS NULL THEN ''DELETE'' WHEN d.presentacion_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.presentacion_id IS NOT NULL THEN (SELECT d.presentacion_id, d.medicamento_id, d.forma_farmaceutica, d.concentracion, d.unidad_medida_id, d.contenido_por_envase, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.presentacion_id, v.medicamento_id, v.forma_farmaceutica, v.concentracion, v.unidad_medida_id, v.contenido_por_envase, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.presentaciones_medicamentos AS v WHERE v.presentacion_id=i.presentacion_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.presentacion_id=i.presentacion_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_interacciones_medicamentos_control ON dbo.interacciones_medicamentos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_interacciones_medicamentos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.interaccion_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.interaccion_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.interaccion_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.interaccion_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.interacciones_medicamentos AS v JOIN inserted AS i ON i.interaccion_id=v.interaccion_id
    LEFT JOIN deleted AS d ON d.interaccion_id=i.interaccion_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''interacciones_medicamentos'',COALESCE(i.interaccion_id,d.interaccion_id),
        CASE WHEN i.interaccion_id IS NULL THEN ''DELETE'' WHEN d.interaccion_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.interaccion_id IS NOT NULL THEN (SELECT d.interaccion_id, d.medicamento_id_1, d.medicamento_id_2, d.nivel_riesgo, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.interaccion_id, v.medicamento_id_1, v.medicamento_id_2, v.nivel_riesgo, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.interacciones_medicamentos AS v WHERE v.interaccion_id=i.interaccion_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.interaccion_id=i.interaccion_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_recetas_medicas_control ON dbo.recetas_medicas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_recetas_medicas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.recetas_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.consultas AS c WITH (UPDLOCK,HOLDLOCK) ON c.consulta_id=d.consulta_id WHERE (d.paciente_id<>c.paciente_id) AND (d.receta_id IN (SELECT receta_id FROM inserted UNION SELECT receta_id FROM deleted))) THROW 51107,N''El paciente de recetas_medicas debe coincidir con el de la consulta.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_ordenes_medicas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.ordenes_medicas AS o WITH (UPDLOCK,HOLDLOCK) ON o.orden_id=d.orden_id JOIN dbo.recetas_medicas AS r WITH (UPDLOCK,HOLDLOCK) ON r.receta_id=d.receta_id WHERE (o.tipo_orden<>''medicamento'' OR o.paciente_id<>r.paciente_id) AND (r.receta_id IN (SELECT receta_id FROM inserted UNION SELECT receta_id FROM deleted))) THROW 51122,N''La referencia de la orden debe coincidir con su tipo y paciente.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.receta_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.receta_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.receta_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.receta_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.recetas_medicas AS v JOIN inserted AS i ON i.receta_id=v.receta_id
    LEFT JOIN deleted AS d ON d.receta_id=i.receta_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''recetas_medicas'',COALESCE(i.receta_id,d.receta_id),
        CASE WHEN i.receta_id IS NULL THEN ''DELETE'' WHEN d.receta_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.receta_id IS NOT NULL THEN (SELECT d.receta_id, d.paciente_id, d.doctor_id, d.consulta_id, d.fecha_emision, d.indicaciones_generales, d.vigente_hasta, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.receta_id, v.paciente_id, v.doctor_id, v.consulta_id, v.fecha_emision, v.indicaciones_generales, v.vigente_hasta, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.recetas_medicas AS v WHERE v.receta_id=i.receta_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.receta_id=i.receta_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_detalle_recetas_control ON dbo.detalle_recetas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_detalle_recetas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.detalle_receta_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.detalle_receta_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.detalle_receta_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.detalle_receta_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.detalle_recetas AS v JOIN inserted AS i ON i.detalle_receta_id=v.detalle_receta_id
    LEFT JOIN deleted AS d ON d.detalle_receta_id=i.detalle_receta_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''detalle_recetas'',COALESCE(i.detalle_receta_id,d.detalle_receta_id),
        CASE WHEN i.detalle_receta_id IS NULL THEN ''DELETE'' WHEN d.detalle_receta_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.detalle_receta_id IS NOT NULL THEN (SELECT d.detalle_receta_id, d.receta_id, d.presentacion_id, d.dosis, d.frecuencia, d.duracion_tratamiento, d.cantidad_total, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.detalle_receta_id, v.receta_id, v.presentacion_id, v.dosis, v.frecuencia, v.duracion_tratamiento, v.cantidad_total, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.detalle_recetas AS v WHERE v.detalle_receta_id=i.detalle_receta_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.detalle_receta_id=i.detalle_receta_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_proveedores_control ON dbo.proveedores
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_proveedores_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.proveedor_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.proveedor_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.proveedor_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.proveedor_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.proveedores AS v JOIN inserted AS i ON i.proveedor_id=v.proveedor_id
    LEFT JOIN deleted AS d ON d.proveedor_id=i.proveedor_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''proveedores'',COALESCE(i.proveedor_id,d.proveedor_id),
        CASE WHEN i.proveedor_id IS NULL THEN ''DELETE'' WHEN d.proveedor_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.proveedor_id IS NOT NULL THEN (SELECT d.proveedor_id, d.nombre_proveedor, d.rfc, d.telefono, d.correo, d.direccion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.proveedor_id, v.nombre_proveedor, v.rfc, v.telefono, v.correo, v.direccion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.proveedores AS v WHERE v.proveedor_id=i.proveedor_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.proveedor_id=i.proveedor_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_lotes_medicamentos_control ON dbo.lotes_medicamentos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_lotes_medicamentos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.lote_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.lote_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.lote_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.lote_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.lotes_medicamentos AS v JOIN inserted AS i ON i.lote_id=v.lote_id
    LEFT JOIN deleted AS d ON d.lote_id=i.lote_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''lotes_medicamentos'',COALESCE(i.lote_id,d.lote_id),
        CASE WHEN i.lote_id IS NULL THEN ''DELETE'' WHEN d.lote_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.lote_id IS NOT NULL THEN (SELECT d.lote_id, d.presentacion_id, d.proveedor_id, d.numero_lote, d.fecha_fabricacion, d.fecha_caducidad, d.costo_unitario, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.lote_id, v.presentacion_id, v.proveedor_id, v.numero_lote, v.fecha_fabricacion, v.fecha_caducidad, v.costo_unitario, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.lotes_medicamentos AS v WHERE v.lote_id=i.lote_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.lote_id=i.lote_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_inventario_farmacia_control ON dbo.inventario_farmacia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_inventario_farmacia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    IF EXISTS(SELECT 1 FROM inserted AS i JOIN deleted AS d ON d.inventario_farmacia_id=i.inventario_farmacia_id WHERE i.cantidad_disponible<>d.cantidad_disponible) AND TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_movimientos_inventario_farmacia_control''),''AFTER'',''DML'')=0 THROW 51200, N''Cambie existencias mediante movimientos de inventario, no editando el saldo.'',1;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.inventario_farmacia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.inventario_farmacia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.inventario_farmacia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.inventario_farmacia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.inventario_farmacia AS v JOIN inserted AS i ON i.inventario_farmacia_id=v.inventario_farmacia_id
    LEFT JOIN deleted AS d ON d.inventario_farmacia_id=i.inventario_farmacia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''inventario_farmacia'',COALESCE(i.inventario_farmacia_id,d.inventario_farmacia_id),
        CASE WHEN i.inventario_farmacia_id IS NULL THEN ''DELETE'' WHEN d.inventario_farmacia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.inventario_farmacia_id IS NOT NULL THEN (SELECT d.inventario_farmacia_id, d.almacen_id, d.lote_id, d.cantidad_disponible, d.cantidad_minima, d.ubicacion_anaquel, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.inventario_farmacia_id, v.almacen_id, v.lote_id, v.cantidad_disponible, v.cantidad_minima, v.ubicacion_anaquel, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.inventario_farmacia AS v WHERE v.inventario_farmacia_id=i.inventario_farmacia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.inventario_farmacia_id=i.inventario_farmacia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_movimientos_inventario_farmacia_control ON dbo.movimientos_inventario_farmacia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_movimientos_inventario_farmacia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
     ;WITH diferencias AS (
    SELECT i.inventario_farmacia_id AS id,CONVERT(BIGINT,i.cantidad)*t.afecta_signo AS delta FROM inserted AS i JOIN dbo.tipos_movimiento_inventario AS t WITH (HOLDLOCK) ON t.tipo_movimiento_id=i.tipo_movimiento_id WHERE i.activo=1
    UNION ALL
    SELECT d.inventario_farmacia_id,-CONVERT(BIGINT,d.cantidad)*t.afecta_signo FROM deleted AS d JOIN dbo.tipos_movimiento_inventario AS t WITH (HOLDLOCK) ON t.tipo_movimiento_id=d.tipo_movimiento_id WHERE d.activo=1
), totales AS (SELECT id,SUM(delta) AS delta FROM diferencias GROUP BY id)
UPDATE v WITH (UPDLOCK) SET cantidad_disponible=CONVERT(INT,CONVERT(BIGINT,v.cantidad_disponible)+t.delta)
FROM dbo.inventario_farmacia AS v JOIN totales AS t ON t.id=v.inventario_farmacia_id WHERE t.delta<>0;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.movimiento_farmacia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.movimiento_farmacia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.movimiento_farmacia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.movimiento_farmacia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.movimientos_inventario_farmacia AS v JOIN inserted AS i ON i.movimiento_farmacia_id=v.movimiento_farmacia_id
    LEFT JOIN deleted AS d ON d.movimiento_farmacia_id=i.movimiento_farmacia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''movimientos_inventario_farmacia'',COALESCE(i.movimiento_farmacia_id,d.movimiento_farmacia_id),
        CASE WHEN i.movimiento_farmacia_id IS NULL THEN ''DELETE'' WHEN d.movimiento_farmacia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.movimiento_farmacia_id IS NOT NULL THEN (SELECT d.movimiento_farmacia_id, d.inventario_farmacia_id, d.tipo_movimiento_id, d.cantidad, d.fecha_movimiento, d.referencia_documento, d.observaciones, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.movimiento_farmacia_id, v.inventario_farmacia_id, v.tipo_movimiento_id, v.cantidad, v.fecha_movimiento, v.referencia_documento, v.observaciones, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.movimientos_inventario_farmacia AS v WHERE v.movimiento_farmacia_id=i.movimiento_farmacia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.movimiento_farmacia_id=i.movimiento_farmacia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_devoluciones_farmacia_control ON dbo.devoluciones_farmacia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_devoluciones_farmacia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.devolucion_farmacia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.devolucion_farmacia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.devolucion_farmacia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.devolucion_farmacia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.devoluciones_farmacia AS v JOIN inserted AS i ON i.devolucion_farmacia_id=v.devolucion_farmacia_id
    LEFT JOIN deleted AS d ON d.devolucion_farmacia_id=i.devolucion_farmacia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''devoluciones_farmacia'',COALESCE(i.devolucion_farmacia_id,d.devolucion_farmacia_id),
        CASE WHEN i.devolucion_farmacia_id IS NULL THEN ''DELETE'' WHEN d.devolucion_farmacia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.devolucion_farmacia_id IS NOT NULL THEN (SELECT d.devolucion_farmacia_id, d.lote_id, d.paciente_id, d.motivo, d.cantidad, d.fecha_devolucion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.devolucion_farmacia_id, v.lote_id, v.paciente_id, v.motivo, v.cantidad, v.fecha_devolucion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.devoluciones_farmacia AS v WHERE v.devolucion_farmacia_id=i.devolucion_farmacia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.devolucion_farmacia_id=i.devolucion_farmacia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_compras_farmacia_control ON dbo.compras_farmacia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_compras_farmacia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    UPDATE p WITH (UPDLOCK) SET total=COALESCE(x.monto,0)
FROM dbo.compras_farmacia AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_compras_farmacia AS d WITH (HOLDLOCK) WHERE d.compra_farmacia_id=p.compra_farmacia_id AND d.activo=1) AS x
WHERE p.total<>COALESCE(x.monto,0) AND p.compra_farmacia_id IN (SELECT compra_farmacia_id FROM inserted UNION SELECT compra_farmacia_id FROM deleted);
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.compra_farmacia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.compra_farmacia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.compra_farmacia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.compra_farmacia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.compras_farmacia AS v JOIN inserted AS i ON i.compra_farmacia_id=v.compra_farmacia_id
    LEFT JOIN deleted AS d ON d.compra_farmacia_id=i.compra_farmacia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''compras_farmacia'',COALESCE(i.compra_farmacia_id,d.compra_farmacia_id),
        CASE WHEN i.compra_farmacia_id IS NULL THEN ''DELETE'' WHEN d.compra_farmacia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.compra_farmacia_id IS NOT NULL THEN (SELECT d.compra_farmacia_id, d.proveedor_id, d.almacen_id, d.fecha_compra, d.numero_factura, d.total, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.compra_farmacia_id, v.proveedor_id, v.almacen_id, v.fecha_compra, v.numero_factura, v.total, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.compras_farmacia AS v WHERE v.compra_farmacia_id=i.compra_farmacia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.compra_farmacia_id=i.compra_farmacia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_detalle_compras_farmacia_control ON dbo.detalle_compras_farmacia
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_detalle_compras_farmacia_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    UPDATE p WITH (UPDLOCK) SET total=COALESCE(x.monto,0)
FROM dbo.compras_farmacia AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_compras_farmacia AS d WITH (HOLDLOCK) WHERE d.compra_farmacia_id=p.compra_farmacia_id AND d.activo=1) AS x
WHERE p.total<>COALESCE(x.monto,0) AND p.compra_farmacia_id IN (SELECT compra_farmacia_id FROM inserted UNION SELECT compra_farmacia_id FROM deleted);
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.detalle_compra_farmacia_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.detalle_compra_farmacia_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.detalle_compra_farmacia_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.detalle_compra_farmacia_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.detalle_compras_farmacia AS v JOIN inserted AS i ON i.detalle_compra_farmacia_id=v.detalle_compra_farmacia_id
    LEFT JOIN deleted AS d ON d.detalle_compra_farmacia_id=i.detalle_compra_farmacia_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''detalle_compras_farmacia'',COALESCE(i.detalle_compra_farmacia_id,d.detalle_compra_farmacia_id),
        CASE WHEN i.detalle_compra_farmacia_id IS NULL THEN ''DELETE'' WHEN d.detalle_compra_farmacia_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.detalle_compra_farmacia_id IS NOT NULL THEN (SELECT d.detalle_compra_farmacia_id, d.compra_farmacia_id, d.presentacion_id, d.cantidad, d.costo_unitario, d.subtotal, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.detalle_compra_farmacia_id, v.compra_farmacia_id, v.presentacion_id, v.cantidad, v.costo_unitario, v.subtotal, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.detalle_compras_farmacia AS v WHERE v.detalle_compra_farmacia_id=i.detalle_compra_farmacia_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.detalle_compra_farmacia_id=i.detalle_compra_farmacia_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_categorias_insumos_control ON dbo.categorias_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_categorias_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.categoria_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.categoria_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.categoria_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.categoria_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.categorias_insumos AS v JOIN inserted AS i ON i.categoria_insumo_id=v.categoria_insumo_id
    LEFT JOIN deleted AS d ON d.categoria_insumo_id=i.categoria_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''categorias_insumos'',COALESCE(i.categoria_insumo_id,d.categoria_insumo_id),
        CASE WHEN i.categoria_insumo_id IS NULL THEN ''DELETE'' WHEN d.categoria_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.categoria_insumo_id IS NOT NULL THEN (SELECT d.categoria_insumo_id, d.nombre, d.descripcion, d.es_material_curacion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.categoria_insumo_id, v.nombre, v.descripcion, v.es_material_curacion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.categorias_insumos AS v WHERE v.categoria_insumo_id=i.categoria_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.categoria_insumo_id=i.categoria_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_fabricantes_insumos_control ON dbo.fabricantes_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_fabricantes_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.fabricante_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.fabricante_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.fabricante_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.fabricante_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.fabricantes_insumos AS v JOIN inserted AS i ON i.fabricante_insumo_id=v.fabricante_insumo_id
    LEFT JOIN deleted AS d ON d.fabricante_insumo_id=i.fabricante_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''fabricantes_insumos'',COALESCE(i.fabricante_insumo_id,d.fabricante_insumo_id),
        CASE WHEN i.fabricante_insumo_id IS NULL THEN ''DELETE'' WHEN d.fabricante_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.fabricante_insumo_id IS NOT NULL THEN (SELECT d.fabricante_insumo_id, d.nombre, d.pais_id, d.telefono, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.fabricante_insumo_id, v.nombre, v.pais_id, v.telefono, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.fabricantes_insumos AS v WHERE v.fabricante_insumo_id=i.fabricante_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.fabricante_insumo_id=i.fabricante_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_insumos_medicos_control ON dbo.insumos_medicos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_insumos_medicos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.insumos_medicos AS v JOIN inserted AS i ON i.insumo_id=v.insumo_id
    LEFT JOIN deleted AS d ON d.insumo_id=i.insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''insumos_medicos'',COALESCE(i.insumo_id,d.insumo_id),
        CASE WHEN i.insumo_id IS NULL THEN ''DELETE'' WHEN d.insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.insumo_id IS NOT NULL THEN (SELECT d.insumo_id, d.categoria_insumo_id, d.fabricante_insumo_id, d.nombre, d.unidad_medida_id, d.es_desechable, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.insumo_id, v.categoria_insumo_id, v.fabricante_insumo_id, v.nombre, v.unidad_medida_id, v.es_desechable, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.insumos_medicos AS v WHERE v.insumo_id=i.insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.insumo_id=i.insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_proveedores_insumos_control ON dbo.proveedores_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_proveedores_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.proveedor_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.proveedor_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.proveedor_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.proveedor_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.proveedores_insumos AS v JOIN inserted AS i ON i.proveedor_insumo_id=v.proveedor_insumo_id
    LEFT JOIN deleted AS d ON d.proveedor_insumo_id=i.proveedor_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''proveedores_insumos'',COALESCE(i.proveedor_insumo_id,d.proveedor_insumo_id),
        CASE WHEN i.proveedor_insumo_id IS NULL THEN ''DELETE'' WHEN d.proveedor_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.proveedor_insumo_id IS NOT NULL THEN (SELECT d.proveedor_insumo_id, d.nombre_proveedor, d.rfc, d.telefono, d.correo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.proveedor_insumo_id, v.nombre_proveedor, v.rfc, v.telefono, v.correo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.proveedores_insumos AS v WHERE v.proveedor_insumo_id=i.proveedor_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.proveedor_insumo_id=i.proveedor_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_lotes_insumos_control ON dbo.lotes_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_lotes_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.lote_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.lote_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.lote_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.lote_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.lotes_insumos AS v JOIN inserted AS i ON i.lote_insumo_id=v.lote_insumo_id
    LEFT JOIN deleted AS d ON d.lote_insumo_id=i.lote_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''lotes_insumos'',COALESCE(i.lote_insumo_id,d.lote_insumo_id),
        CASE WHEN i.lote_insumo_id IS NULL THEN ''DELETE'' WHEN d.lote_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.lote_insumo_id IS NOT NULL THEN (SELECT d.lote_insumo_id, d.insumo_id, d.proveedor_insumo_id, d.numero_lote, d.fecha_fabricacion, d.fecha_caducidad, d.costo_unitario, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.lote_insumo_id, v.insumo_id, v.proveedor_insumo_id, v.numero_lote, v.fecha_fabricacion, v.fecha_caducidad, v.costo_unitario, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.lotes_insumos AS v WHERE v.lote_insumo_id=i.lote_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.lote_insumo_id=i.lote_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_inventario_insumos_control ON dbo.inventario_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_inventario_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    IF EXISTS(SELECT 1 FROM inserted AS i JOIN deleted AS d ON d.inventario_insumo_id=i.inventario_insumo_id WHERE i.cantidad_disponible<>d.cantidad_disponible) AND TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_movimientos_inventario_insumos_control''),''AFTER'',''DML'')=0 THROW 51200, N''Cambie existencias mediante movimientos de inventario, no editando el saldo.'',1;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.inventario_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.inventario_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.inventario_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.inventario_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.inventario_insumos AS v JOIN inserted AS i ON i.inventario_insumo_id=v.inventario_insumo_id
    LEFT JOIN deleted AS d ON d.inventario_insumo_id=i.inventario_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''inventario_insumos'',COALESCE(i.inventario_insumo_id,d.inventario_insumo_id),
        CASE WHEN i.inventario_insumo_id IS NULL THEN ''DELETE'' WHEN d.inventario_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.inventario_insumo_id IS NOT NULL THEN (SELECT d.inventario_insumo_id, d.almacen_id, d.lote_insumo_id, d.cantidad_disponible, d.cantidad_minima, d.ubicacion_anaquel, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.inventario_insumo_id, v.almacen_id, v.lote_insumo_id, v.cantidad_disponible, v.cantidad_minima, v.ubicacion_anaquel, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.inventario_insumos AS v WHERE v.inventario_insumo_id=i.inventario_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.inventario_insumo_id=i.inventario_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_movimientos_inventario_insumos_control ON dbo.movimientos_inventario_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_movimientos_inventario_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
     ;WITH diferencias AS (
    SELECT i.inventario_insumo_id AS id,CONVERT(BIGINT,i.cantidad)*t.afecta_signo AS delta FROM inserted AS i JOIN dbo.tipos_movimiento_inventario AS t WITH (HOLDLOCK) ON t.tipo_movimiento_id=i.tipo_movimiento_id WHERE i.activo=1
    UNION ALL
    SELECT d.inventario_insumo_id,-CONVERT(BIGINT,d.cantidad)*t.afecta_signo FROM deleted AS d JOIN dbo.tipos_movimiento_inventario AS t WITH (HOLDLOCK) ON t.tipo_movimiento_id=d.tipo_movimiento_id WHERE d.activo=1
), totales AS (SELECT id,SUM(delta) AS delta FROM diferencias GROUP BY id)
UPDATE v WITH (UPDLOCK) SET cantidad_disponible=CONVERT(INT,CONVERT(BIGINT,v.cantidad_disponible)+t.delta)
FROM dbo.inventario_insumos AS v JOIN totales AS t ON t.id=v.inventario_insumo_id WHERE t.delta<>0;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.movimiento_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.movimiento_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.movimiento_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.movimiento_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.movimientos_inventario_insumos AS v JOIN inserted AS i ON i.movimiento_insumo_id=v.movimiento_insumo_id
    LEFT JOIN deleted AS d ON d.movimiento_insumo_id=i.movimiento_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''movimientos_inventario_insumos'',COALESCE(i.movimiento_insumo_id,d.movimiento_insumo_id),
        CASE WHEN i.movimiento_insumo_id IS NULL THEN ''DELETE'' WHEN d.movimiento_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.movimiento_insumo_id IS NOT NULL THEN (SELECT d.movimiento_insumo_id, d.inventario_insumo_id, d.tipo_movimiento_id, d.cantidad, d.fecha_movimiento, d.referencia_documento, d.observaciones, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.movimiento_insumo_id, v.inventario_insumo_id, v.tipo_movimiento_id, v.cantidad, v.fecha_movimiento, v.referencia_documento, v.observaciones, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.movimientos_inventario_insumos AS v WHERE v.movimiento_insumo_id=i.movimiento_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.movimiento_insumo_id=i.movimiento_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_compras_insumos_control ON dbo.compras_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_compras_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    UPDATE p WITH (UPDLOCK) SET total=COALESCE(x.monto,0)
FROM dbo.compras_insumos AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_compras_insumos AS d WITH (HOLDLOCK) WHERE d.compra_insumo_id=p.compra_insumo_id AND d.activo=1) AS x
WHERE p.total<>COALESCE(x.monto,0) AND p.compra_insumo_id IN (SELECT compra_insumo_id FROM inserted UNION SELECT compra_insumo_id FROM deleted);
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.compra_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.compra_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.compra_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.compra_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.compras_insumos AS v JOIN inserted AS i ON i.compra_insumo_id=v.compra_insumo_id
    LEFT JOIN deleted AS d ON d.compra_insumo_id=i.compra_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''compras_insumos'',COALESCE(i.compra_insumo_id,d.compra_insumo_id),
        CASE WHEN i.compra_insumo_id IS NULL THEN ''DELETE'' WHEN d.compra_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.compra_insumo_id IS NOT NULL THEN (SELECT d.compra_insumo_id, d.proveedor_insumo_id, d.almacen_id, d.fecha_compra, d.numero_factura, d.total, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.compra_insumo_id, v.proveedor_insumo_id, v.almacen_id, v.fecha_compra, v.numero_factura, v.total, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.compras_insumos AS v WHERE v.compra_insumo_id=i.compra_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.compra_insumo_id=i.compra_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_detalle_compras_insumos_control ON dbo.detalle_compras_insumos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_detalle_compras_insumos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    UPDATE p WITH (UPDLOCK) SET total=COALESCE(x.monto,0)
FROM dbo.compras_insumos AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_compras_insumos AS d WITH (HOLDLOCK) WHERE d.compra_insumo_id=p.compra_insumo_id AND d.activo=1) AS x
WHERE p.total<>COALESCE(x.monto,0) AND p.compra_insumo_id IN (SELECT compra_insumo_id FROM inserted UNION SELECT compra_insumo_id FROM deleted);
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.detalle_compra_insumo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.detalle_compra_insumo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.detalle_compra_insumo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.detalle_compra_insumo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.detalle_compras_insumos AS v JOIN inserted AS i ON i.detalle_compra_insumo_id=v.detalle_compra_insumo_id
    LEFT JOIN deleted AS d ON d.detalle_compra_insumo_id=i.detalle_compra_insumo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''detalle_compras_insumos'',COALESCE(i.detalle_compra_insumo_id,d.detalle_compra_insumo_id),
        CASE WHEN i.detalle_compra_insumo_id IS NULL THEN ''DELETE'' WHEN d.detalle_compra_insumo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.detalle_compra_insumo_id IS NOT NULL THEN (SELECT d.detalle_compra_insumo_id, d.compra_insumo_id, d.insumo_id, d.cantidad, d.costo_unitario, d.subtotal, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.detalle_compra_insumo_id, v.compra_insumo_id, v.insumo_id, v.cantidad, v.costo_unitario, v.subtotal, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.detalle_compras_insumos AS v WHERE v.detalle_compra_insumo_id=i.detalle_compra_insumo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.detalle_compra_insumo_id=i.detalle_compra_insumo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_equipos_medicos_control ON dbo.equipos_medicos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_equipos_medicos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.equipo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.equipo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.equipo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.equipo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.equipos_medicos AS v JOIN inserted AS i ON i.equipo_id=v.equipo_id
    LEFT JOIN deleted AS d ON d.equipo_id=i.equipo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''equipos_medicos'',COALESCE(i.equipo_id,d.equipo_id),
        CASE WHEN i.equipo_id IS NULL THEN ''DELETE'' WHEN d.equipo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.equipo_id IS NOT NULL THEN (SELECT d.equipo_id, d.hospital_id, d.area_id, d.nombre_equipo, d.marca, d.modelo, d.numero_serie, d.fecha_adquisicion, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.equipo_id, v.hospital_id, v.area_id, v.nombre_equipo, v.marca, v.modelo, v.numero_serie, v.fecha_adquisicion, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.equipos_medicos AS v WHERE v.equipo_id=i.equipo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.equipo_id=i.equipo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_mantenimientos_equipos_control ON dbo.mantenimientos_equipos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_mantenimientos_equipos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.mantenimiento_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.mantenimiento_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.mantenimiento_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.mantenimiento_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.mantenimientos_equipos AS v JOIN inserted AS i ON i.mantenimiento_id=v.mantenimiento_id
    LEFT JOIN deleted AS d ON d.mantenimiento_id=i.mantenimiento_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''mantenimientos_equipos'',COALESCE(i.mantenimiento_id,d.mantenimiento_id),
        CASE WHEN i.mantenimiento_id IS NULL THEN ''DELETE'' WHEN d.mantenimiento_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.mantenimiento_id IS NOT NULL THEN (SELECT d.mantenimiento_id, d.equipo_id, d.tipo_mantenimiento, d.fecha_mantenimiento, d.tecnico_responsable, d.costo, d.observaciones, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.mantenimiento_id, v.equipo_id, v.tipo_mantenimiento, v.fecha_mantenimiento, v.tecnico_responsable, v.costo, v.observaciones, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.mantenimientos_equipos AS v WHERE v.mantenimiento_id=i.mantenimiento_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.mantenimiento_id=i.mantenimiento_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_servicios_hospitalarios_control ON dbo.servicios_hospitalarios
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_servicios_hospitalarios_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.precios_servicios AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.servicios_hospitalarios AS s WITH (UPDLOCK,HOLDLOCK) ON s.servicio_id=p.servicio_id WHERE (s.hospital_id IS NOT NULL AND p.hospital_id<>s.hospital_id) AND (s.servicio_id IN (SELECT servicio_id FROM inserted UNION SELECT servicio_id FROM deleted))) THROW 51116,N''El precio debe corresponder al hospital del servicio.'',1;
IF EXISTS (SELECT 1 FROM dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cuentas_pacientes AS p WITH (UPDLOCK,HOLDLOCK) ON p.cuenta_paciente_id=c.cuenta_paciente_id JOIN dbo.servicios_hospitalarios AS s WITH (UPDLOCK,HOLDLOCK) ON s.servicio_id=c.servicio_id WHERE (s.hospital_id IS NOT NULL AND p.hospital_id<>s.hospital_id) AND (s.servicio_id IN (SELECT servicio_id FROM inserted UNION SELECT servicio_id FROM deleted))) THROW 51117,N''El cargo debe corresponder a un servicio del hospital de la cuenta.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.servicio_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.servicio_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.servicio_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.servicio_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.servicios_hospitalarios AS v JOIN inserted AS i ON i.servicio_id=v.servicio_id
    LEFT JOIN deleted AS d ON d.servicio_id=i.servicio_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''servicios_hospitalarios'',COALESCE(i.servicio_id,d.servicio_id),
        CASE WHEN i.servicio_id IS NULL THEN ''DELETE'' WHEN d.servicio_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.servicio_id IS NOT NULL THEN (SELECT d.servicio_id, d.hospital_id, d.nombre_servicio, d.categoria, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.servicio_id, v.hospital_id, v.nombre_servicio, v.categoria, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.servicios_hospitalarios AS v WHERE v.servicio_id=i.servicio_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.servicio_id=i.servicio_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_precios_servicios_control ON dbo.precios_servicios
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_precios_servicios_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.precios_servicios AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.servicios_hospitalarios AS s WITH (UPDLOCK,HOLDLOCK) ON s.servicio_id=p.servicio_id WHERE (s.hospital_id IS NOT NULL AND p.hospital_id<>s.hospital_id) AND (p.precio_servicio_id IN (SELECT precio_servicio_id FROM inserted UNION SELECT precio_servicio_id FROM deleted))) THROW 51116,N''El precio debe corresponder al hospital del servicio.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.precio_servicio_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.precio_servicio_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.precio_servicio_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.precio_servicio_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.precios_servicios AS v JOIN inserted AS i ON i.precio_servicio_id=v.precio_servicio_id
    LEFT JOIN deleted AS d ON d.precio_servicio_id=i.precio_servicio_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''precios_servicios'',COALESCE(i.precio_servicio_id,d.precio_servicio_id),
        CASE WHEN i.precio_servicio_id IS NULL THEN ''DELETE'' WHEN d.precio_servicio_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.precio_servicio_id IS NOT NULL THEN (SELECT d.precio_servicio_id, d.servicio_id, d.hospital_id, d.precio, d.moneda_id, d.vigente_desde, d.vigente_hasta, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.precio_servicio_id, v.servicio_id, v.hospital_id, v.precio, v.moneda_id, v.vigente_desde, v.vigente_hasta, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.precios_servicios AS v WHERE v.precio_servicio_id=i.precio_servicio_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.precio_servicio_id=i.precio_servicio_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_convenios_empresariales_control ON dbo.convenios_empresariales
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_convenios_empresariales_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.convenio_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.convenio_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.convenio_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.convenio_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.convenios_empresariales AS v JOIN inserted AS i ON i.convenio_id=v.convenio_id
    LEFT JOIN deleted AS d ON d.convenio_id=i.convenio_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''convenios_empresariales'',COALESCE(i.convenio_id,d.convenio_id),
        CASE WHEN i.convenio_id IS NULL THEN ''DELETE'' WHEN d.convenio_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.convenio_id IS NOT NULL THEN (SELECT d.convenio_id, d.hospital_id, d.nombre_empresa, d.rfc, d.descuento_porcentaje, d.fecha_inicio, d.fecha_fin, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.convenio_id, v.hospital_id, v.nombre_empresa, v.rfc, v.descuento_porcentaje, v.fecha_inicio, v.fecha_fin, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.convenios_empresariales AS v WHERE v.convenio_id=i.convenio_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.convenio_id=i.convenio_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_cuentas_pacientes_control ON dbo.cuentas_pacientes
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_cuentas_pacientes_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.cuentas_pacientes AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.admisiones AS a WITH (UPDLOCK,HOLDLOCK) ON a.admision_id=c.admision_id WHERE (c.paciente_id<>a.paciente_id OR c.hospital_id<>a.hospital_id) AND (c.cuenta_paciente_id IN (SELECT cuenta_paciente_id FROM inserted UNION SELECT cuenta_paciente_id FROM deleted))) THROW 51115,N''La cuenta debe coincidir con el paciente y hospital de su admision.'',1;
IF EXISTS (SELECT 1 FROM dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cuentas_pacientes AS p WITH (UPDLOCK,HOLDLOCK) ON p.cuenta_paciente_id=c.cuenta_paciente_id JOIN dbo.servicios_hospitalarios AS s WITH (UPDLOCK,HOLDLOCK) ON s.servicio_id=c.servicio_id WHERE (s.hospital_id IS NOT NULL AND p.hospital_id<>s.hospital_id) AND (p.cuenta_paciente_id IN (SELECT cuenta_paciente_id FROM inserted UNION SELECT cuenta_paciente_id FROM deleted))) THROW 51117,N''El cargo debe corresponder a un servicio del hospital de la cuenta.'',1;
IF EXISTS (SELECT 1 FROM dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cuentas_pacientes AS c WITH (UPDLOCK,HOLDLOCK) ON c.cuenta_paciente_id=f.cuenta_paciente_id WHERE (f.hospital_id<>c.hospital_id) AND (c.cuenta_paciente_id IN (SELECT cuenta_paciente_id FROM inserted UNION SELECT cuenta_paciente_id FROM deleted))) THROW 51118,N''La factura debe pertenecer al hospital de la cuenta.'',1;
    DECLARE @cuentas NVARCHAR(MAX);
SELECT @cuentas=N''[''+STUFF((SELECT N'',''+CONVERT(NVARCHAR(20),q.cuenta_paciente_id) FROM (SELECT cuenta_paciente_id FROM inserted UNION SELECT cuenta_paciente_id FROM deleted) AS q FOR XML PATH(''''),TYPE).value(''.'',''nvarchar(max)''),1,1,N'''')+N'']'';
IF @cuentas IS NOT NULL EXEC dbo.usp_recalcular_saldos @cuentas=@cuentas;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.cuenta_paciente_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.cuenta_paciente_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.cuenta_paciente_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.cuenta_paciente_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.cuentas_pacientes AS v JOIN inserted AS i ON i.cuenta_paciente_id=v.cuenta_paciente_id
    LEFT JOIN deleted AS d ON d.cuenta_paciente_id=i.cuenta_paciente_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''cuentas_pacientes'',COALESCE(i.cuenta_paciente_id,d.cuenta_paciente_id),
        CASE WHEN i.cuenta_paciente_id IS NULL THEN ''DELETE'' WHEN d.cuenta_paciente_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.cuenta_paciente_id IS NOT NULL THEN (SELECT d.cuenta_paciente_id, d.paciente_id, d.hospital_id, d.admision_id, d.fecha_apertura, d.saldo_actual, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.cuenta_paciente_id, v.paciente_id, v.hospital_id, v.admision_id, v.fecha_apertura, v.saldo_actual, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.cuentas_pacientes AS v WHERE v.cuenta_paciente_id=i.cuenta_paciente_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.cuenta_paciente_id=i.cuenta_paciente_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_cargos_cuenta_paciente_control ON dbo.cargos_cuenta_paciente
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_cargos_cuenta_paciente_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cuentas_pacientes AS p WITH (UPDLOCK,HOLDLOCK) ON p.cuenta_paciente_id=c.cuenta_paciente_id JOIN dbo.servicios_hospitalarios AS s WITH (UPDLOCK,HOLDLOCK) ON s.servicio_id=c.servicio_id WHERE (s.hospital_id IS NOT NULL AND p.hospital_id<>s.hospital_id) AND (c.cargo_id IN (SELECT cargo_id FROM inserted UNION SELECT cargo_id FROM deleted))) THROW 51117,N''El cargo debe corresponder a un servicio del hospital de la cuenta.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_facturas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) ON f.factura_id=d.factura_id JOIN dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) ON c.cargo_id=d.cargo_id WHERE (f.cuenta_paciente_id<>c.cuenta_paciente_id) AND (c.cargo_id IN (SELECT cargo_id FROM inserted UNION SELECT cargo_id FROM deleted))) THROW 51119,N''El cargo facturado debe pertenecer a la misma cuenta de la factura.'',1;
    DECLARE @cuentas NVARCHAR(MAX);
SELECT @cuentas=N''[''+STUFF((SELECT N'',''+CONVERT(NVARCHAR(20),q.cuenta_paciente_id) FROM (SELECT cuenta_paciente_id FROM inserted UNION SELECT cuenta_paciente_id FROM deleted) AS q FOR XML PATH(''''),TYPE).value(''.'',''nvarchar(max)''),1,1,N'''')+N'']'';
IF @cuentas IS NOT NULL EXEC dbo.usp_recalcular_saldos @cuentas=@cuentas;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.cargo_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.cargo_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.cargo_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.cargo_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.cargos_cuenta_paciente AS v JOIN inserted AS i ON i.cargo_id=v.cargo_id
    LEFT JOIN deleted AS d ON d.cargo_id=i.cargo_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''cargos_cuenta_paciente'',COALESCE(i.cargo_id,d.cargo_id),
        CASE WHEN i.cargo_id IS NULL THEN ''DELETE'' WHEN d.cargo_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.cargo_id IS NOT NULL THEN (SELECT d.cargo_id, d.cuenta_paciente_id, d.servicio_id, d.descripcion, d.cantidad, d.precio_unitario, d.subtotal, d.fecha_cargo, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.cargo_id, v.cuenta_paciente_id, v.servicio_id, v.descripcion, v.cantidad, v.precio_unitario, v.subtotal, v.fecha_cargo, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.cargos_cuenta_paciente AS v WHERE v.cargo_id=i.cargo_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.cargo_id=i.cargo_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_metodos_pago_control ON dbo.metodos_pago
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_metodos_pago_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.pagos AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.metodos_pago AS m WITH (UPDLOCK,HOLDLOCK) ON m.metodo_pago_id=p.metodo_pago_id WHERE (p.activo=1 AND m.requiere_referencia=1 AND NULLIF(LTRIM(RTRIM(p.referencia_transaccion)),'''') IS NULL) AND (m.metodo_pago_id IN (SELECT metodo_pago_id FROM inserted UNION SELECT metodo_pago_id FROM deleted))) THROW 51126,N''El metodo de pago requiere una referencia de transaccion.'',1;
    
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.metodo_pago_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.metodo_pago_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.metodo_pago_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.metodo_pago_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.metodos_pago AS v JOIN inserted AS i ON i.metodo_pago_id=v.metodo_pago_id
    LEFT JOIN deleted AS d ON d.metodo_pago_id=i.metodo_pago_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''metodos_pago'',COALESCE(i.metodo_pago_id,d.metodo_pago_id),
        CASE WHEN i.metodo_pago_id IS NULL THEN ''DELETE'' WHEN d.metodo_pago_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.metodo_pago_id IS NOT NULL THEN (SELECT d.metodo_pago_id, d.nombre, d.requiere_referencia, d.descripcion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.metodo_pago_id, v.nombre, v.requiere_referencia, v.descripcion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.metodos_pago AS v WHERE v.metodo_pago_id=i.metodo_pago_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.metodo_pago_id=i.metodo_pago_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_facturas_control ON dbo.facturas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_facturas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) JOIN dbo.cuentas_pacientes AS c WITH (UPDLOCK,HOLDLOCK) ON c.cuenta_paciente_id=f.cuenta_paciente_id WHERE (f.hospital_id<>c.hospital_id) AND (f.factura_id IN (SELECT factura_id FROM inserted UNION SELECT factura_id FROM deleted))) THROW 51118,N''La factura debe pertenecer al hospital de la cuenta.'',1;
IF EXISTS (SELECT 1 FROM dbo.detalle_facturas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) ON f.factura_id=d.factura_id JOIN dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) ON c.cargo_id=d.cargo_id WHERE (f.cuenta_paciente_id<>c.cuenta_paciente_id) AND (f.factura_id IN (SELECT factura_id FROM inserted UNION SELECT factura_id FROM deleted))) THROW 51119,N''El cargo facturado debe pertenecer a la misma cuenta de la factura.'',1;
IF EXISTS (SELECT 1 FROM dbo.pagos AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) ON f.factura_id=p.factura_id WHERE (p.activo=1 AND (f.activo=0 OR LOWER(LTRIM(RTRIM(f.estatus))) IN (''cancelada'',''cancelado''))) AND (f.factura_id IN (SELECT factura_id FROM inserted UNION SELECT factura_id FROM deleted))) THROW 51127,N''No puede haber pagos activos en una factura cancelada o inactiva.'',1;
    UPDATE p WITH (UPDLOCK) SET subtotal=COALESCE(x.monto,0)
FROM dbo.facturas AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_facturas AS d WITH (HOLDLOCK) WHERE d.factura_id=p.factura_id AND d.activo=1) AS x
WHERE p.subtotal<>COALESCE(x.monto,0) AND p.factura_id IN (SELECT factura_id FROM inserted UNION SELECT factura_id FROM deleted); DECLARE @cuentas NVARCHAR(MAX);
SELECT @cuentas=N''[''+STUFF((SELECT N'',''+CONVERT(NVARCHAR(20),q.cuenta_paciente_id) FROM (SELECT cuenta_paciente_id FROM inserted UNION SELECT cuenta_paciente_id FROM deleted) AS q FOR XML PATH(''''),TYPE).value(''.'',''nvarchar(max)''),1,1,N'''')+N'']'';
IF @cuentas IS NOT NULL EXEC dbo.usp_recalcular_saldos @cuentas=@cuentas;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.factura_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.factura_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.factura_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.factura_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.facturas AS v JOIN inserted AS i ON i.factura_id=v.factura_id
    LEFT JOIN deleted AS d ON d.factura_id=i.factura_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''facturas'',COALESCE(i.factura_id,d.factura_id),
        CASE WHEN i.factura_id IS NULL THEN ''DELETE'' WHEN d.factura_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.factura_id IS NOT NULL THEN (SELECT d.factura_id, d.cuenta_paciente_id, d.hospital_id, d.folio_fiscal, d.fecha_emision, d.subtotal, d.impuestos, d.total, d.estatus, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.factura_id, v.cuenta_paciente_id, v.hospital_id, v.folio_fiscal, v.fecha_emision, v.subtotal, v.impuestos, v.total, v.estatus, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.facturas AS v WHERE v.factura_id=i.factura_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.factura_id=i.factura_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_detalle_facturas_control ON dbo.detalle_facturas
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_detalle_facturas_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.detalle_facturas AS d WITH (UPDLOCK,HOLDLOCK) JOIN dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) ON f.factura_id=d.factura_id JOIN dbo.cargos_cuenta_paciente AS c WITH (UPDLOCK,HOLDLOCK) ON c.cargo_id=d.cargo_id WHERE (f.cuenta_paciente_id<>c.cuenta_paciente_id) AND (d.detalle_factura_id IN (SELECT detalle_factura_id FROM inserted UNION SELECT detalle_factura_id FROM deleted))) THROW 51119,N''El cargo facturado debe pertenecer a la misma cuenta de la factura.'',1;
    UPDATE p WITH (UPDLOCK) SET subtotal=COALESCE(x.monto,0)
FROM dbo.facturas AS p
OUTER APPLY (SELECT SUM(d.subtotal) AS monto FROM dbo.detalle_facturas AS d WITH (HOLDLOCK) WHERE d.factura_id=p.factura_id AND d.activo=1) AS x
WHERE p.subtotal<>COALESCE(x.monto,0) AND p.factura_id IN (SELECT factura_id FROM inserted UNION SELECT factura_id FROM deleted); DECLARE @cuentas NVARCHAR(MAX);
SELECT @cuentas=N''[''+STUFF((SELECT N'',''+CONVERT(NVARCHAR(20),q.cuenta_paciente_id) FROM (SELECT f.cuenta_paciente_id FROM dbo.facturas AS f JOIN (SELECT factura_id FROM inserted UNION SELECT factura_id FROM deleted) AS ids ON ids.factura_id=f.factura_id) AS q FOR XML PATH(''''),TYPE).value(''.'',''nvarchar(max)''),1,1,N'''')+N'']'';
IF @cuentas IS NOT NULL EXEC dbo.usp_recalcular_saldos @cuentas=@cuentas;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.detalle_factura_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.detalle_factura_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.detalle_factura_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.detalle_factura_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.detalle_facturas AS v JOIN inserted AS i ON i.detalle_factura_id=v.detalle_factura_id
    LEFT JOIN deleted AS d ON d.detalle_factura_id=i.detalle_factura_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''detalle_facturas'',COALESCE(i.detalle_factura_id,d.detalle_factura_id),
        CASE WHEN i.detalle_factura_id IS NULL THEN ''DELETE'' WHEN d.detalle_factura_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.detalle_factura_id IS NOT NULL THEN (SELECT d.detalle_factura_id, d.factura_id, d.cargo_id, d.descripcion, d.cantidad, d.precio_unitario, d.subtotal, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.detalle_factura_id, v.factura_id, v.cargo_id, v.descripcion, v.cantidad, v.precio_unitario, v.subtotal, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.detalle_facturas AS v WHERE v.detalle_factura_id=i.detalle_factura_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.detalle_factura_id=i.detalle_factura_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_pagos_control ON dbo.pagos
AFTER INSERT,UPDATE,DELETE
AS
BEGIN
    IF ROWCOUNT_BIG()=0 RETURN;
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(OBJECT_ID(N''dbo.tr_pagos_control''),''AFTER'',''DML'')>1 RETURN;
    DECLARE @usuario INT=TRY_CONVERT(INT,SESSION_CONTEXT(N''usuario_id''));
    IF SESSION_CONTEXT(N''usuario_id'') IS NOT NULL AND (@usuario IS NULL OR NOT EXISTS(SELECT 1 FROM dbo.usuarios WHERE usuario_id=@usuario AND activo=1))
        THROW 51202,N''El contexto de auditoria debe identificar a un usuario activo existente.'',1;
    
    IF EXISTS (SELECT 1 FROM dbo.pagos AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.metodos_pago AS m WITH (UPDLOCK,HOLDLOCK) ON m.metodo_pago_id=p.metodo_pago_id WHERE (p.activo=1 AND m.requiere_referencia=1 AND NULLIF(LTRIM(RTRIM(p.referencia_transaccion)),'''') IS NULL) AND (p.pago_id IN (SELECT pago_id FROM inserted UNION SELECT pago_id FROM deleted))) THROW 51126,N''El metodo de pago requiere una referencia de transaccion.'',1;
IF EXISTS (SELECT 1 FROM dbo.pagos AS p WITH (UPDLOCK,HOLDLOCK) JOIN dbo.facturas AS f WITH (UPDLOCK,HOLDLOCK) ON f.factura_id=p.factura_id WHERE (p.activo=1 AND (f.activo=0 OR LOWER(LTRIM(RTRIM(f.estatus))) IN (''cancelada'',''cancelado''))) AND (p.pago_id IN (SELECT pago_id FROM inserted UNION SELECT pago_id FROM deleted))) THROW 51127,N''No puede haber pagos activos en una factura cancelada o inactiva.'',1;
    DECLARE @cuentas NVARCHAR(MAX);
SELECT @cuentas=N''[''+STUFF((SELECT N'',''+CONVERT(NVARCHAR(20),q.cuenta_paciente_id) FROM (SELECT f.cuenta_paciente_id FROM dbo.facturas AS f JOIN (SELECT factura_id FROM inserted UNION SELECT factura_id FROM deleted) AS ids ON ids.factura_id=f.factura_id) AS q FOR XML PATH(''''),TYPE).value(''.'',''nvarchar(max)''),1,1,N'''')+N'']'';
IF @cuentas IS NOT NULL EXEC dbo.usp_recalcular_saldos @cuentas=@cuentas;
    UPDATE v SET
        fecha_modificacion=CASE WHEN d.pago_id IS NOT NULL THEN SYSDATETIME() ELSE v.fecha_modificacion END,
        creado_por=CASE WHEN d.pago_id IS NULL THEN COALESCE(v.creado_por,@usuario) ELSE d.creado_por END,
        fecha_creacion=CASE WHEN d.pago_id IS NULL THEN v.fecha_creacion ELSE d.fecha_creacion END,
        modificado_por=CASE WHEN d.pago_id IS NOT NULL THEN COALESCE(@usuario,v.modificado_por) ELSE v.modificado_por END
    FROM dbo.pagos AS v JOIN inserted AS i ON i.pago_id=v.pago_id
    LEFT JOIN deleted AS d ON d.pago_id=i.pago_id;
    INSERT dbo.bitacora_auditoria(usuario_id,tabla_afectada,registro_id,accion,detalle,creado_por)
    SELECT @usuario,''pagos'',COALESCE(i.pago_id,d.pago_id),
        CASE WHEN i.pago_id IS NULL THEN ''DELETE'' WHEN d.pago_id IS NULL THEN ''INSERT''
             WHEN i.activo=0 AND d.activo=1 THEN ''BAJA_LOGICA'' WHEN i.activo=1 AND d.activo=0 THEN ''REACTIVACION'' ELSE ''UPDATE'' END,
        (SELECT ORIGINAL_LOGIN() AS login_sql,
          JSON_QUERY(CASE WHEN d.pago_id IS NOT NULL THEN (SELECT d.pago_id, d.factura_id, d.metodo_pago_id, d.monto, d.fecha_pago, d.referencia_transaccion, d.fecha_creacion, d.fecha_modificacion, d.creado_por, d.modificado_por, d.activo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) END) AS antes,
          JSON_QUERY((SELECT v.pago_id, v.factura_id, v.metodo_pago_id, v.monto, v.fecha_pago, v.referencia_transaccion, v.fecha_creacion, v.fecha_modificacion, v.creado_por, v.modificado_por, v.activo FROM dbo.pagos AS v WHERE v.pago_id=i.pago_id FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)) AS despues
          FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER), @usuario
    FROM inserted AS i FULL OUTER JOIN deleted AS d ON d.pago_id=i.pago_id;
END;';
    EXEC sys.sp_executesql N'CREATE OR ALTER TRIGGER dbo.tr_bitacora_inmutable ON dbo.bitacora_auditoria
INSTEAD OF UPDATE,DELETE
AS
BEGIN
    THROW 51203,N''La bitacora conserva el historial: no admite edicion ni borrado ordinario.'',1;
END;';
    EXEC sys.sp_executesql N'IF EXISTS(SELECT 1 FROM sys.extended_properties WHERE class=0 AND name=N''HospitalDB_mejoras_version'') EXEC sys.sp_updateextendedproperty @name=N''HospitalDB_mejoras_version'',@value=N''2026-11-26_v2''; ELSE EXEC sys.sp_addextendedproperty @name=N''HospitalDB_mejoras_version'',@value=N''2026-11-26_v2'';';
    COMMIT TRANSACTION;
    PRINT N'HospitalDB actualizado. Duplicados: sin cambios por indicacion del usuario.';
END TRY
BEGIN CATCH
    IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
