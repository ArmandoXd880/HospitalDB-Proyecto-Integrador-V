# HospitalDB — Proyecto Integrador V

Sistema integral de gestión hospitalaria | Ingeniería Informática | TecNM, Instituto Tecnológico Superior de Monclova.

## Objetivo

Diseñar, documentar y validar un sistema de información hospitalario que integre operaciones clínicas y administrativas, seguridad de acceso, infraestructura de red y cumplimiento normativo.

## Organización

| Directorio | Contenido |
|---|---|
| [01-Fundamentacion](01-Fundamentacion/) | Diagnóstico, objetivos, matriz de autoría |
| [02-Analisis-y-Modelado](02-Analisis-y-Modelado/) | RF/RNF, UML, casos de uso y prototipos |
| [03-Base-de-Datos](03-Base-de-Datos/) | Diseño, normalización, diccionario, SQL y portabilidad |
| [04-Redes](04-Redes/) | LAN, VLSM, SITE, seguridad y Packet Tracer |
| [05-Legislacion](05-Legislacion/) | Privacidad, contratos, licencias y riesgos jurídicos |
| [06-Sistema](06-Sistema/) | Autenticación, conexión a los motores y pruebas |
| [07-Documentacion-Final](07-Documentacion-Final/) | Memoria técnica y manual |

## Estado inicial

- [x] Esquema inicial SQL Server incorporado (112 declaraciones CREATE TABLE).
- [x] Registrar distribución nominal: Armando (56 tablas) y Josue (56 tablas).
- [ ] Validar integridad, catálogos y normalización; confirmar cantidad por integrante con el docente.
- [ ] Ejecutar y probar SQL Server; preparar DML con datos ficticios.
- [ ] Elegir e implementar motor libre y probar Hot Swap.
- [ ] Documentar modelos y 10 consultas con álgebra relacional.
- [ ] Diseñar y probar autenticación segura, red y documentación jurídica.
- [ ] Integrar memoria técnica y evidencias.

La versión SQL inicial no se ha ejecutado ni certificado. Consultar [instrucciones del motor](03-Base-de-Datos/SQL-Server/README.md) antes de utilizarla.

## Colaboración

Dos integrantes; al menos 50 tablas por persona. Armando trabaja en `desarrollo-a` (pacientes, citas, hospitalización, laboratorio, recursos humanos y tres catálogos); Josue en `desarrollo-b` (seguridad, infraestructura, farmacia, insumos, facturación y catálogos restantes). Consultar la [matriz de responsabilidades](01-Fundamentacion/Matriz-de-responsabilidades.md) y la [asignación nominal CSV](01-Fundamentacion/Asignacion-tablas.csv). Consultar [CONTRIBUTING.md](CONTRIBUTING.md). Cada estudiante debe conservar su repositorio público individual conforme a las instrucciones docentes; confirmar si se acepta un fork.

## Seguridad

Proyecto académico. Utilizar exclusivamente datos de prueba ficticios y credenciales de laboratorio no reutilizadas. No subir expedientes reales, contraseñas, archivos de configuración privados, copias de producción ni números de control en el repositorio público. No se ha elegido una licencia de distribución del proyecto.
