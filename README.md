<p align="center"><img src="Resources/logo.png" width="160" alt="Logo de Quitamarcas"></p>
<h1 align="center">Quitamarcas</h1>
<p align="center">App para macOS que quita marcas de agua de PDF sin estropear el resto del documento.</p>

![Ventana de Quitamarcas con la página antes y después](Resources/captura.jpg)

## Qué hace

- Detecta marcas de agua: texto en diagonal, elementos semitransparentes, imágenes repetidas y sellos.
- Muestra cada página antes y después, y te deja elegir qué se quita.
- Si no detecta una marca, haces clic en ella y la busca en las demás páginas.
- El texto sigue siendo nítido y seleccionable: no convierte las páginas en imágenes.
- Guarda una copia, `documento (sin marca).pdf`. El original no se modifica.
- Todo ocurre en tu Mac. No envía nada a ningún sitio.

## Instalación

Requiere macOS 14 o posterior, en Apple Silicon o Intel.

1. Descarga `Quitamarcas.zip` de la [última versión](../../releases/latest) y descomprímelo.
2. Mueve `Quitamarcas.app` a Aplicaciones y ábrela.
3. La app no está notarizada por Apple, así que macOS la bloqueará la primera vez. Para permitirla, ve a Ajustes del Sistema > Privacidad y seguridad y pulsa «Abrir igualmente».

## Límites

- No quita marcas fundidas en la imagen, como las de los escaneos. La app avisa cuando una página es una sola imagen.
- No abre PDF protegidos ni quita contraseñas.
- Si el PDF está firmado digitalmente, la firma deja de ser válida en la copia.

## Uso responsable

Úsala solo con documentos tuyos o que tengas permiso para modificar.

## Compilar

Necesitas Xcode. No hay dependencias externas.

```bash
./scripts/build-app.sh
swift test
```

Para comprobar que reescribir tus propios PDF no cambia ningún píxel:

```bash
PDF_CORPUS=/ruta/a/tus/pdf swift test
```

## Licencia

[MIT](LICENSE)
