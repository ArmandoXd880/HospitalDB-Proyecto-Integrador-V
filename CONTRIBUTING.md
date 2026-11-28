# Guía de colaboración

- main: versiones consolidadas y revisadas.
- develop: integración y pruebas.
- desarrollo-a: Armando (56 tablas).
- desarrollo-b: Josue (56 tablas).

La [matriz de responsabilidades](01-Fundamentacion/Matriz-de-responsabilidades.md) identifica todas las tablas y sus responsables. Las actividades globales de las otras materias se acordarán por separado.

Antes de trabajar, actualizar la rama propia desde develop. Cada integrante registra sus commits con su cuenta y abre un Pull Request hacia develop, indicando entregable, tablas afectadas y pruebas realizadas. Revisar entre ambos los cambios y resolver conflictos antes de integrar. Promover a main cuando se haya revisado el avance.

No reescribir el historial compartido ni modificar el SQL consolidado simultáneamente sin coordinación. Usar archivos separados por módulo para documentación y cambios propuestos. Para los cambios de esquema acordar las dependencias y el orden de ejecución, y comprobar ambos motores.

No publicar credenciales reales ni datos personales. No subir binarios de compilación ni respaldos de bases de datos.
