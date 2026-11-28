# Matriz de responsabilidades — HospitalDB

Distribución acordada por Armando para los dos integrantes. Esquema base: 112 tablas SQL Server, 56 por integrante. Una sola base integrada; la autoría identifica la responsabilidad funcional y técnica de cada tabla, no bases separadas. Confirmar con el docente que acepta 56 tablas por persona.

| Integrante | Rama | Módulo | Tablas |
|---|---|---|---:|
| Armando | `desarrollo-a` | Pacientes | 11 |
| Armando | `desarrollo-a` | Citas y consultas | 9 |
| Armando | `desarrollo-a` | Hospitalización y expediente | 10 |
| Armando | `desarrollo-a` | Laboratorio e imagenología | 8 |
| Armando | `desarrollo-a` | Recursos humanos | 15 |
| Armando | `desarrollo-a` | Catálogos generales | 3 |
| Josue | `desarrollo-b` | Seguridad y auditoría | 5 |
| Josue | `desarrollo-b` | Catálogos restantes | 8 |
| Josue | `desarrollo-b` | Infraestructura hospitalaria | 9 |
| Josue | `desarrollo-b` | Farmacia | 14 |
| Josue | `desarrollo-b` | Insumos y equipamiento | 11 |
| Josue | `desarrollo-b` | Administración y facturación | 9 |
| Armando | | **Subtotal** | **56** |
| Josue | | **Subtotal** | **56** |
| | | **Total** | **112** |

## Asignación nominal

### Armando — 56 tablas

| N.º | Tabla | Módulo |
|---:|---|---|
| 1 | `dbo.pacientes` | Pacientes |
| 2 | `dbo.contactos_emergencia` | Pacientes |
| 3 | `dbo.alergias` | Pacientes |
| 4 | `dbo.pacientes_alergias` | Pacientes |
| 5 | `dbo.antecedentes_medicos_familiares` | Pacientes |
| 6 | `dbo.aseguradoras` | Pacientes |
| 7 | `dbo.polizas_seguro` | Pacientes |
| 8 | `dbo.pacientes_seguros` | Pacientes |
| 9 | `dbo.discapacidades` | Pacientes |
| 10 | `dbo.pacientes_discapacidades` | Pacientes |
| 11 | `dbo.tutores_responsables` | Pacientes |
| 12 | `dbo.tipos_cita` | Citas y consultas |
| 13 | `dbo.estatus_citas` | Citas y consultas |
| 14 | `dbo.citas` | Citas y consultas |
| 15 | `dbo.motivos_consulta` | Citas y consultas |
| 16 | `dbo.catalogo_cie10` | Citas y consultas |
| 17 | `dbo.consultas` | Citas y consultas |
| 18 | `dbo.diagnosticos` | Citas y consultas |
| 19 | `dbo.signos_vitales` | Citas y consultas |
| 20 | `dbo.notas_medicas` | Citas y consultas |
| 21 | `dbo.expedientes_clinicos` | Hospitalización y expediente |
| 22 | `dbo.admisiones` | Hospitalización y expediente |
| 23 | `dbo.tipos_alta` | Hospitalización y expediente |
| 24 | `dbo.altas_medicas` | Hospitalización y expediente |
| 25 | `dbo.hospitalizaciones` | Hospitalización y expediente |
| 26 | `dbo.tipos_cirugia` | Hospitalización y expediente |
| 27 | `dbo.cirugias` | Hospitalización y expediente |
| 28 | `dbo.procedimientos_medicos` | Hospitalización y expediente |
| 29 | `dbo.consentimientos_informados` | Hospitalización y expediente |
| 30 | `dbo.evolucion_pacientes` | Hospitalización y expediente |
| 31 | `dbo.tipos_estudio_laboratorio` | Laboratorio e imagenología |
| 32 | `dbo.estudios_laboratorio` | Laboratorio e imagenología |
| 33 | `dbo.resultados_laboratorio` | Laboratorio e imagenología |
| 34 | `dbo.tipos_estudio_imagenologia` | Laboratorio e imagenología |
| 35 | `dbo.estudios_imagenologia` | Laboratorio e imagenología |
| 36 | `dbo.resultados_imagenologia` | Laboratorio e imagenología |
| 37 | `dbo.ordenes_medicas` | Laboratorio e imagenología |
| 38 | `dbo.detalle_ordenes_medicas` | Laboratorio e imagenología |
| 39 | `dbo.departamentos_rh` | Recursos humanos |
| 40 | `dbo.puestos` | Recursos humanos |
| 41 | `dbo.tipos_contrato` | Recursos humanos |
| 42 | `dbo.empleados` | Recursos humanos |
| 43 | `dbo.especialidades_medicas` | Recursos humanos |
| 44 | `dbo.doctores` | Recursos humanos |
| 45 | `dbo.doctores_especialidades` | Recursos humanos |
| 46 | `dbo.cedulas_profesionales` | Recursos humanos |
| 47 | `dbo.turnos` | Recursos humanos |
| 48 | `dbo.horarios_empleados` | Recursos humanos |
| 49 | `dbo.contratos_laborales` | Recursos humanos |
| 50 | `dbo.nominas` | Recursos humanos |
| 51 | `dbo.asistencias` | Recursos humanos |
| 52 | `dbo.vacaciones_permisos` | Recursos humanos |
| 53 | `dbo.capacitaciones` | Recursos humanos |
| 54 | `dbo.tipos_sangre` | Catálogos generales |
| 55 | `dbo.generos` | Catálogos generales |
| 56 | `dbo.estados_civiles` | Catálogos generales |

### Josue — 56 tablas

| N.º | Tabla | Módulo |
|---:|---|---|
| 1 | `dbo.usuarios` | Seguridad y auditoría |
| 2 | `dbo.roles` | Seguridad y auditoría |
| 3 | `dbo.permisos` | Seguridad y auditoría |
| 4 | `dbo.roles_permisos` | Seguridad y auditoría |
| 5 | `dbo.bitacora_auditoria` | Seguridad y auditoría |
| 6 | `dbo.paises` | Catálogos restantes |
| 7 | `dbo.estados` | Catálogos restantes |
| 8 | `dbo.ciudades` | Catálogos restantes |
| 9 | `dbo.codigos_postales` | Catálogos restantes |
| 10 | `dbo.ocupaciones` | Catálogos restantes |
| 11 | `dbo.monedas` | Catálogos restantes |
| 12 | `dbo.unidades_medida` | Catálogos restantes |
| 13 | `dbo.tipos_movimiento_inventario` | Catálogos restantes |
| 14 | `dbo.hospitales` | Infraestructura hospitalaria |
| 15 | `dbo.edificios` | Infraestructura hospitalaria |
| 16 | `dbo.pisos` | Infraestructura hospitalaria |
| 17 | `dbo.areas` | Infraestructura hospitalaria |
| 18 | `dbo.consultorios` | Infraestructura hospitalaria |
| 19 | `dbo.quirofanos` | Infraestructura hospitalaria |
| 20 | `dbo.habitaciones` | Infraestructura hospitalaria |
| 21 | `dbo.camas` | Infraestructura hospitalaria |
| 22 | `dbo.almacenes` | Infraestructura hospitalaria |
| 23 | `dbo.categorias_medicamentos` | Farmacia |
| 24 | `dbo.laboratorios_farmaceuticos` | Farmacia |
| 25 | `dbo.medicamentos` | Farmacia |
| 26 | `dbo.presentaciones_medicamentos` | Farmacia |
| 27 | `dbo.interacciones_medicamentos` | Farmacia |
| 28 | `dbo.recetas_medicas` | Farmacia |
| 29 | `dbo.detalle_recetas` | Farmacia |
| 30 | `dbo.proveedores` | Farmacia |
| 31 | `dbo.lotes_medicamentos` | Farmacia |
| 32 | `dbo.inventario_farmacia` | Farmacia |
| 33 | `dbo.movimientos_inventario_farmacia` | Farmacia |
| 34 | `dbo.devoluciones_farmacia` | Farmacia |
| 35 | `dbo.compras_farmacia` | Farmacia |
| 36 | `dbo.detalle_compras_farmacia` | Farmacia |
| 37 | `dbo.categorias_insumos` | Insumos y equipamiento |
| 38 | `dbo.fabricantes_insumos` | Insumos y equipamiento |
| 39 | `dbo.insumos_medicos` | Insumos y equipamiento |
| 40 | `dbo.proveedores_insumos` | Insumos y equipamiento |
| 41 | `dbo.lotes_insumos` | Insumos y equipamiento |
| 42 | `dbo.inventario_insumos` | Insumos y equipamiento |
| 43 | `dbo.movimientos_inventario_insumos` | Insumos y equipamiento |
| 44 | `dbo.compras_insumos` | Insumos y equipamiento |
| 45 | `dbo.detalle_compras_insumos` | Insumos y equipamiento |
| 46 | `dbo.equipos_medicos` | Insumos y equipamiento |
| 47 | `dbo.mantenimientos_equipos` | Insumos y equipamiento |
| 48 | `dbo.servicios_hospitalarios` | Administración y facturación |
| 49 | `dbo.precios_servicios` | Administración y facturación |
| 50 | `dbo.convenios_empresariales` | Administración y facturación |
| 51 | `dbo.cuentas_pacientes` | Administración y facturación |
| 52 | `dbo.cargos_cuenta_paciente` | Administración y facturación |
| 53 | `dbo.metodos_pago` | Administración y facturación |
| 54 | `dbo.facturas` | Administración y facturación |
| 55 | `dbo.detalle_facturas` | Administración y facturación |
| 56 | `dbo.pagos` | Administración y facturación |

La misma asignación se conserva en [el archivo CSV](Asignacion-tablas.csv) para facilitar la preparación del diccionario de datos.

## Responsabilidades por integrante

- Documentar el modelo relacional, dependencias funcionales, normalización hasta BCNF y diccionario de sus tablas, incluyendo clasificación de datos personales.
- Preparar y validar DDL y DML de sus tablas en SQL Server y el motor libre elegido, con 5 a 10 registros ficticios por tabla, así como consultas y evidencias acordadas.
- Identificar su autoría en los encabezados de los scripts finales, casos de uso y requisitos de sus módulos.
- Coordinar dependencias cruzadas (por ejemplo, pacientes, usuarios, empleados, camas y farmacia) y validar conjuntamente la integridad del esquema consolidado.

El reparto de actividades globales de AMSI, Redes y Legislación se acordará aparte para equilibrar la carga. Esta matriz no certifica ejecución ni normalización.
