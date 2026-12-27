# Mac Vision OCR PDF

Mac Vision OCR PDF cli is a Swift command-line tool that adds invisible, searchable OCR text layers to images and PDFs using Apple's Vision framework.

## Features
- **Image and PDF input support** - Process PNG, JPG, and PDF files
- **Batch processing** - Process entire directories and subdirectories of documents at once, preserving directory structure
- **Intelligent text layer detection** - Automatically skips PDFs that already have text layers (override with `--redo-ocr`)
- **Multi-page PDF support** - Processes all pages in PDF documents
- **Invisible text layer** - OCR text is completely invisible but fully selectable and searchable
- **High-resolution recognition** - PDF pages are rendered at 2x for OCR
- **Original quality preservation** - Avoids recompression to maintain pristine quality of original PDFs
- **Accurate text positioning** - OCR text precisely overlays the original image content
- **Safety features** - Keeps originals (`--inplace` makes a backup), continues on errors, quality verification
- **Progress tracking** - Real-time progress display, explicit logging of output paths, and detailed log files
- **Debug mode** - Visualize recognized text bounding boxes for testing

## How It Works
The tool uses Apple's Vision framework to perform OCR and detect text bounding boxes. The recognized text is then rendered as an **invisible text layer** positioned precisely over the original image content. This creates a search-optimized PDF where:
- The visual appearance remains unchanged (no visible text overlay)
- Text can be selected, copied, and searched
- The PDF is fully searchable by content
- Pages of the original PDF are copied without recompression

## Requirements
- macOS 12+ (Monterey or later), Apple Silicon or Intel
- To build from source: Xcode or its Command Line Tools (`xcode-select --install`)

## Installation
### Homebrew
```sh
brew tap artemc/macocrmypdf https://github.com/artemc/macOCRmyPDF
brew install artemc/macocrmypdf/macocrpdf
```
Use the full name to install: Homebrew then trusts this formula without asking you to trust the whole tap.

Update:
```sh
brew update
brew upgrade macocrpdf
```

Uninstall:
```sh
brew uninstall macocrpdf
brew untap artemc/macocrmypdf
```

### Build from Source
```sh
git clone https://github.com/artemc/macOCRmyPDF
cd macOCRmyPDF
swiftc -O macocrpdf.swift -o macocrpdf
```

## Usage
The examples run a binary built from source. If you installed with Homebrew, type `macocrpdf` instead of `./macocrpdf`.

`./macocrpdf --help` lists all options.

### Single File Mode
Process a single image or PDF file:
```sh
./macocrpdf <input_file> [<output_pdf>] [--debug] [--redo-ocr]
```
Without `output_pdf` the result is saved next to the input as `<name>_ocr.pdf`: `scan.pdf` becomes `scan_ocr.pdf`. An image that shares its name with another supported file keeps its extension: `scan.png` next to `scan.pdf` becomes `scan.png_ocr.pdf`. An existing output file is overwritten.

#### Examples
- Process a single image:
  ```sh
  ./macocrpdf image.png output.pdf
  ```
- Save the result as `scanned_ocr.pdf`:
  ```sh
  ./macocrpdf scanned.pdf
  ```
- Process a PDF without text layer:
  ```sh
  ./macocrpdf scanned.pdf output.pdf
  ```
- Force reprocessing of a PDF that already has a text layer:
  ```sh
  ./macocrpdf scanned.pdf output.pdf --redo-ocr
  ```
- Enable debug mode (shows bounding boxes and recognized text):
  ```sh
  ./macocrpdf image.png output.pdf --debug
  ```

#### Replace a PDF
```sh
./macocrpdf scan.pdf --inplace
# scan.pdf      - with the text layer
# scan.pdf.bak  - the original
```
This works only with PDF files. An existing `scan.pdf.bak` is never overwritten: the tool stops with an error and changes nothing, or skips the file if it already has a text layer. If processing fails, the original stays in place.

### Directory Batch Mode
Process entire directories of documents:
```sh
./macocrpdf <input_dir> [<output_dir>] [--inplace] [--recursive | -r] [--debug] [--redo-ocr]
```

#### Default Mode
Creates an adjacent directory with `-ocr` suffix:
```sh
./macocrpdf /path/to/documents/
# Creates: /path/to/documents-ocr/
#   ├── file1.pdf
#   ├── file2.pdf
#   └── file3.pdf
```

#### Custom Output Directory
Specify a custom output location:
```sh
./macocrpdf /path/to/documents/ /path/to/output/
# Creates OCR files in: /path/to/output/
```

#### Recursive Mode
Process files in all subdirectories dynamically, preserving the directory structure:
```sh
./macocrpdf /path/to/documents/ --recursive
# Or use the short flag:
./macocrpdf /path/to/documents/ -r
```

#### Inplace Mode
Processes files in place with selective backup (only processed files are backed up):
```sh
./macocrpdf /path/to/documents/ --inplace
# Note: Cannot be combined with custom output directory (mutually exclusive)
# Original:                  After processing:
# documents/                 documents/              documents-source/
# ├── new.png               ├── new.pdf ✅          └── new.png (backup)
# ├── has-text.pdf          ├── has-text.pdf ✅
# ├── README.md       →     ├── README.md ✅
# └── archive/              └── archive/ ✅
#     └── old.txt               └── old.txt
```

**Smart backup strategy**:
- Files that need processing → Moved to `-source` backup BEFORE processing
- PDFs with existing text layers → Stay in place (no backup needed)
- Subdirectories → Stay in place (preserved completely)
- Non-processable files → Stay in place (README, etc.)

If processing a file fails, its original is moved back from `-source`. If the `-source` directory already exists, the tool stops before changing anything.

**Safety guarantee**: Only files that are actually modified get backed up to `-source`. Everything else stays untouched in the original directory. The backup contains pristine originals of processed files only.

### Batch Processing Features
- **Progress display**: Shows current file count (e.g., "Processing 5/20") and logs specific output paths upon success
- **Automatic skipping**: Files with existing text layers are skipped (override with `--redo-ocr`)
- **Recursive structures**: Preserves directory hierarchy dynamically when processing subdirectories
- **Name conflicts**: If `a.pdf` and `a.png` are in the same directory, the results are `a.pdf` and `a.png.pdf`
- **Error resilience**: One failed file doesn't stop the batch
- **Quality verification**: Warns about suspiciously low OCR results
- **Detailed logging**: Creates `ocr-process.log` in current directory
- **Summary report**: Shows processed, skipped, and failed counts

### Behavior
- **PDFs with existing text layers** are automatically skipped to prevent double-processing. `--redo-ocr` replaces their invisible text; visible text stays and is not added again
- **Image files** (PNG, JPG, JPEG) are converted to searchable PDFs
- **Image-only PDFs** have an invisible OCR text layer added to each page
- **Pages that cannot be recognized** are copied without a text layer, and a warning lists their numbers. If no page can be recognized, the file fails
- **Password-protected PDFs** are not processed and are reported as failed
- **Originals are never modified** without `--inplace`. If the output path is the input file or directory itself, the tool stops with an error
- **Failed files** are logged but don't interrupt batch processing
- All output preserves the original visual appearance with invisible, selectable text

### Exit Codes
- `0` - done, including skipped files and pages without recognized text
- `1` - wrong arguments, a single file failed, or a directory could not be processed at all
- `2` - some files in a directory failed

### Limitations
- Links, bookmarks, annotations, form fields and metadata of the original PDF are not carried over to the result
- `--redo-ocr` replaces only text stored as invisible. An old text layer hidden in another way, such as under the page image, is kept, and new text is not added over it
- The text language is detected automatically only on macOS 13 or later

### Important Notes
- **Conflicting options**: You cannot use both a custom output directory and `--inplace` flag together. They are mutually exclusive:
  - Custom output directory means "put results elsewhere"
  - `--inplace` means "process in the original directory"
  - If both are specified, the tool will exit with an error message

## Releasing
For maintainers. Push a `vX.Y.Z` tag on a commit that is already in `main`:
```sh
git tag v1.2.3
git push origin v1.2.3
```
GitHub Actions builds and tests a universal binary, publishes the release and updates `Formula/macocrpdf.rb` in `main`. Don't edit the formula by hand.

## License
This project is licensed under the MIT License.

## Contributing
Pull requests are welcome! Please open an issue for any major changes first.

## Acknowledgments
This project uses [Apple's Vision framework for OCR](https://developer.apple.com/documentation/vision/locating-and-displaying-recognized-text) and PDFKit for PDF generation.

