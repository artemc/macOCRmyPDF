# Reference

[Back to the README](../README.md)

## One file

```
macocrpdf <file> [<result.pdf>] [--inplace] [--redo-ocr] [--debug]
```

| You run | You get |
|---|---|
| `macocrpdf scan.pdf` | `scan_ocr.pdf` |
| `macocrpdf scan.png` | `scan_ocr.pdf`, or `scan.png_ocr.pdf` if there is also a `scan.pdf` or `scan.jpg` |
| `macocrpdf scan.pdf result.pdf` | `result.pdf` |
| `macocrpdf scan.pdf --inplace` | `scan.pdf` with text, the original is `scan.pdf.bak` |

- A result from an earlier run is overwritten. The input file never is, except with `--inplace`.
- `--inplace` for one file works only with PDFs. It never overwrites an existing `.bak`:
  it stops with an error and changes nothing.
- If something fails, the original stays in place.

## A folder

```
macocrpdf <folder> [<result folder>] [--inplace] [--recursive] [--redo-ocr] [--debug]
```

It takes PDF, PNG, JPG and JPEG files. With `--recursive` (or `-r`) it also takes
subfolders and keeps their structure.

| You run | Results | Originals |
|---|---|---|
| `macocrpdf Scans` | `Scans-ocr` | stay in `Scans` |
| `macocrpdf Scans Done` | `Done` | stay in `Scans` |
| `macocrpdf Scans --inplace` | `Scans` | move to `Scans-source` |

- `a.pdf` and `a.png` in one folder become `a.pdf` and `a.png.pdf`.
- `--inplace` moves only the files it processes. Everything else stays where it is.
  If a file fails, its original comes back.
- If `Scans-source` already exists, `--inplace` stops before changing anything.
- One failed file does not stop the rest. The summary at the end lists the failed files.
- What happened to each file is added to `ocr-process.log` in the current folder.

## Options

| Option | What it does |
|---|---|
| `--inplace` | Replace the originals and keep a backup. Cannot be used with a result path |
| `--recursive`, `-r` | Include subfolders |
| `--redo-ocr` | Recognize PDFs that already have text |
| `--debug` | Print what was recognized and draw a frame around each line |
| `--help`, `-h` | Show the help |
| `--` | Everything after it is a path, even if it starts with `-` |

## PDFs that already have text

They are skipped. With `--redo-ocr` the old invisible text is replaced with the new one.
Visible text stays and is not added a second time.

Some programs hide the old text under the picture instead of marking it as invisible.
Such text stays, and new text is not added over it.

## Pages that could not be recognized

They are copied without a new text layer, and a warning gives their numbers.
If no page could be recognized, the file fails and no result is written.
A "low quality" warning means that almost no text was found in the file.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Done. Skipped files and pages without recognized text also count as done |
| 1 | Wrong arguments, one file failed, or the folder could not be processed at all |
| 2 | Some files in the folder failed |

## Remove

```sh
brew uninstall macocrpdf
brew untap artemc/macocrmypdf
```

## Releasing

For maintainers. Push a `vX.Y.Z` tag on a commit that is already in `main`:

```sh
git tag v1.2.3
git push origin v1.2.3
```

GitHub Actions builds and tests one binary for Apple Silicon and Intel, publishes the
release and updates `Formula/macocrpdf.rb` in `main`. Don't edit the formula by hand.
