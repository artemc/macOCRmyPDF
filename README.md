# <img src="docs/icon.png" width="40" align="top" alt=""> macOCRmyPDF

**Search and copy text in scanned PDFs and photos on your Mac.**

A fork of [m8rge/macOCRmyPDF](https://github.com/m8rge/macOCRmyPDF) that keeps the
original quality of scans, can redo bad OCR and installs with Homebrew.

One command adds an invisible text layer. The page looks the same, but now you can
find a word, select a line and copy it. macOS recognizes the text itself, so your
documents are not sent anywhere.

<p><picture>
  <source media="(max-width: 600px)" srcset="docs/macocrpdf-narrow.webp">
  <img src="docs/macocrpdf.webp" alt="The command macocrpdf scan.pdf makes scan_ocr.pdf. Searching for a word finds nothing in scan.pdf and finds it twice in scan_ocr.pdf">
</picture></p>

## Quick start

You need macOS 12 or later, on Apple Silicon or Intel, and [Homebrew](https://brew.sh).

```sh
brew tap artemc/macocrmypdf https://github.com/artemc/macOCRmyPDF
brew install artemc/macocrmypdf/macocrpdf
```

Then give it a scan:

```sh
macocrpdf scan.pdf
```

The result is `scan_ocr.pdf` in the same folder. PNG and JPG files work too.

## What you can do

```sh
macocrpdf scan.pdf result.pdf      # choose the name of the result
macocrpdf scan.pdf --inplace       # replace the file, keep the original as scan.pdf.bak
macocrpdf ~/Scans                  # a whole folder, results go to ~/Scans-ocr
macocrpdf ~/Scans --recursive      # with subfolders
macocrpdf ~/Scans --inplace        # replace the files, originals go to ~/Scans-source
macocrpdf old.pdf --redo-ocr       # replace a bad text layer with a new one
```

`macocrpdf --help` lists everything.

## Your files are safe

- Originals stay as they are. Only `--inplace` replaces them, and it keeps a backup.
- Pages are copied without recompression, so scans do not lose quality.
- PDFs that already have text are skipped.
- If a page cannot be recognized, it stays in the result and you see its number.

## What it does not do

- Links, bookmarks, notes and form fields of the original PDF are not copied to the result.
- PDFs with a password are not processed.
- On macOS 12 the language of the text is not detected automatically.

Not on a Mac? Look at [OCRmyPDF](https://github.com/ocrmypdf/OCRmyPDF).

## More

- [Reference](docs/reference.md): names of the results, folders, the log, exit codes
- Update: `brew update && brew upgrade macocrpdf`
- Build from source: `swiftc -O macocrpdf.swift -o macocrpdf`, then `./test.sh` runs the tests

Found a problem? [Open an issue](https://github.com/artemc/macOCRmyPDF/issues).

## License

MIT

Text is recognized by [Apple's Vision framework](https://developer.apple.com/documentation/vision).
The background in the picture is a
[photo by Taylor Leopold](https://unsplash.com/photos/OHS0yA7OkrQ)
on [Unsplash](https://unsplash.com/license).
