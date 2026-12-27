#!/bin/bash

# Test suite for macOCRmyPDF batch processing
# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

TESTS_PASSED=0
TESTS_FAILED=0
TEST_DIR="test_temp"

# Cleanup function
cleanup() {
    echo -e "\n${BLUE}Cleaning up test files...${NC}"
    rm -rf "$TEST_DIR"
    rm -f ocr-process.log
}

# Setup
setup() {
    echo -e "${BLUE}Setting up test environment...${NC}"
    cleanup
    mkdir -p "$TEST_DIR"

    # Check if we have the test image
    if [ ! -f "in.png" ]; then
        echo -e "${RED}Error: in.png not found. Please ensure test image exists.${NC}"
        exit 1
    fi

    # Check if binary exists
    if [ ! -f "./macocrpdf" ]; then
        echo -e "${YELLOW}Binary not found, compiling...${NC}"
        swiftc macocrpdf.swift -o macocrpdf
        if [ $? -ne 0 ]; then
            echo -e "${RED}Compilation failed!${NC}"
            exit 1
        fi
    fi
}

# Test result helper
assert_success() {
    if [ $? -eq 0 ]; then
        echo -e "${GREEN}✓ PASS${NC}: $1"
        ((TESTS_PASSED++))
        return 0
    else
        echo -e "${RED}✗ FAIL${NC}: $1"
        ((TESTS_FAILED++))
        return 1
    fi
}

assert_file_exists() {
    if [ -f "$1" ]; then
        echo -e "${GREEN}✓ PASS${NC}: File exists: $1"
        ((TESTS_PASSED++))
        return 0
    else
        echo -e "${RED}✗ FAIL${NC}: File does not exist: $1"
        ((TESTS_FAILED++))
        return 1
    fi
}

assert_dir_exists() {
    if [ -d "$1" ]; then
        echo -e "${GREEN}✓ PASS${NC}: Directory exists: $1"
        ((TESTS_PASSED++))
        return 0
    else
        echo -e "${RED}✗ FAIL${NC}: Directory does not exist: $1"
        ((TESTS_FAILED++))
        return 1
    fi
}

assert_file_not_exists() {
    if [ ! -f "$1" ]; then
        echo -e "${GREEN}✓ PASS${NC}: File correctly does not exist: $1"
        ((TESTS_PASSED++))
        return 0
    else
        echo -e "${RED}✗ FAIL${NC}: File should not exist: $1"
        ((TESTS_FAILED++))
        return 1
    fi
}

assert_not_exists() {
    [ ! -e "$1" ]
    assert_success "Does not exist: $1"
}

assert_contains() {
    if grep -q "$2" "$1"; then
        echo -e "${GREEN}✓ PASS${NC}: File contains '$2'"
        ((TESTS_PASSED++))
        return 0
    else
        echo -e "${RED}✗ FAIL${NC}: File does not contain '$2'"
        ((TESTS_FAILED++))
        return 1
    fi
}

# Test 1: Single file mode (backward compatibility)
test_single_file_mode() {
    echo -e "\n${BLUE}=== Test 1: Single File Mode (Backward Compatibility) ===${NC}"

    ./macocrpdf in.png "$TEST_DIR/single-output.pdf" 2>&1 | grep -q "Processing complete"
    assert_success "Single file processing completes"

    assert_file_exists "$TEST_DIR/single-output.pdf"

    # Verify original unchanged
    assert_file_exists "in.png"
}

# Test 2: Directory mode with default output
test_directory_default_mode() {
    echo -e "\n${BLUE}=== Test 2: Directory Mode - Default Output ===${NC}"

    # Create test directory with files
    mkdir -p "$TEST_DIR/docs"
    cp in.png "$TEST_DIR/docs/file1.png"
    cp in.png "$TEST_DIR/docs/file2.png"

    ./macocrpdf "$TEST_DIR/docs/" > /dev/null 2>&1
    assert_success "Directory processing with default output"

    assert_dir_exists "$TEST_DIR/docs-ocr"
    assert_file_exists "$TEST_DIR/docs-ocr/file1.pdf"
    assert_file_exists "$TEST_DIR/docs-ocr/file2.pdf"

    # Verify filenames preserved (no -ocr suffix)
    assert_file_not_exists "$TEST_DIR/docs-ocr/file1-ocr.pdf"

    # Verify originals unchanged
    assert_file_exists "$TEST_DIR/docs/file1.png"
    assert_file_exists "$TEST_DIR/docs/file2.png"
}

# Test 3: Directory mode with custom output
test_directory_custom_output() {
    echo -e "\n${BLUE}=== Test 3: Directory Mode - Custom Output ===${NC}"

    mkdir -p "$TEST_DIR/input"
    mkdir -p "$TEST_DIR/custom-output"
    cp in.png "$TEST_DIR/input/doc1.png"
    cp in.png "$TEST_DIR/input/doc2.png"

    ./macocrpdf "$TEST_DIR/input/" "$TEST_DIR/custom-output/" > /dev/null 2>&1
    assert_success "Directory processing with custom output"

    assert_file_exists "$TEST_DIR/custom-output/doc1.pdf"
    assert_file_exists "$TEST_DIR/custom-output/doc2.pdf"

    # Verify originals unchanged
    assert_file_exists "$TEST_DIR/input/doc1.png"
    assert_file_exists "$TEST_DIR/input/doc2.png"
}

# Test 4: Inplace mode
test_inplace_mode() {
    echo -e "\n${BLUE}=== Test 4: Inplace Mode ===${NC}"

    mkdir -p "$TEST_DIR/inplace"
    cp in.png "$TEST_DIR/inplace/report.png"
    cp in.png "$TEST_DIR/inplace/scan.png"

    # Get checksums of original files before processing
    CHECKSUM1=$(md5 -q "$TEST_DIR/inplace/report.png" 2>/dev/null || md5sum "$TEST_DIR/inplace/report.png" | awk '{print $1}')
    CHECKSUM2=$(md5 -q "$TEST_DIR/inplace/scan.png" 2>/dev/null || md5sum "$TEST_DIR/inplace/scan.png" | awk '{print $1}')

    ./macocrpdf "$TEST_DIR/inplace/" --inplace 2>&1 | grep -q "Created backup directory"
    assert_success "Inplace mode executes"

    assert_dir_exists "$TEST_DIR/inplace-source"
    assert_file_exists "$TEST_DIR/inplace-source/report.png"
    assert_file_exists "$TEST_DIR/inplace-source/scan.png"

    assert_file_exists "$TEST_DIR/inplace/report.pdf"
    assert_file_exists "$TEST_DIR/inplace/scan.pdf"

    # Verify originals moved (not copied)
    assert_file_not_exists "$TEST_DIR/inplace/report.png"
    assert_file_not_exists "$TEST_DIR/inplace/scan.png"

    # CRITICAL: Verify backup files were NOT modified during processing
    CHECKSUM1_AFTER=$(md5 -q "$TEST_DIR/inplace-source/report.png" 2>/dev/null || md5sum "$TEST_DIR/inplace-source/report.png" | awk '{print $1}')
    CHECKSUM2_AFTER=$(md5 -q "$TEST_DIR/inplace-source/scan.png" 2>/dev/null || md5sum "$TEST_DIR/inplace-source/scan.png" | awk '{print $1}')

    if [ "$CHECKSUM1" = "$CHECKSUM1_AFTER" ] && [ "$CHECKSUM2" = "$CHECKSUM2_AFTER" ]; then
        echo -e "${GREEN}✓ PASS${NC}: Backup files remain untouched"
        ((TESTS_PASSED++))
    else
        echo -e "${RED}✗ FAIL${NC}: Backup files were modified during processing!"
        ((TESTS_FAILED++))
    fi
}

# Test 5: Skip behavior for files with existing text layers
test_skip_existing_text_layer() {
    echo -e "\n${BLUE}=== Test 5: Skip Files with Existing Text Layers ===${NC}"

    mkdir -p "$TEST_DIR/skip-test"
    cp in.png "$TEST_DIR/skip-test/new.png"

    # First process to create OCR PDF
    ./macocrpdf "$TEST_DIR/skip-test/" > /dev/null 2>&1

    # Copy OCR'd PDF back to input directory
    cp "$TEST_DIR/skip-test-ocr/new.pdf" "$TEST_DIR/skip-test/already-ocr.pdf"

    # Clear log
    rm -f ocr-process.log

    # Process again
    ./macocrpdf "$TEST_DIR/skip-test/" 2>&1 | grep -q "Skipped.*1"
    assert_success "Files with text layers are skipped"

    # Check log contains skip message
    if [ -f ocr-process.log ]; then
        assert_contains "ocr-process.log" "Skipped already-ocr.pdf"
    fi
}

# Test 6: Error handling for corrupt files
test_error_handling() {
    echo -e "\n${BLUE}=== Test 6: Error Handling for Corrupt Files ===${NC}"

    mkdir -p "$TEST_DIR/error-test"
    cp in.png "$TEST_DIR/error-test/good.png"
    echo "not a pdf" > "$TEST_DIR/error-test/corrupt.pdf"

    # Clear log
    rm -f ocr-process.log

    ./macocrpdf "$TEST_DIR/error-test/" 2>&1 | grep -q "Failed.*1"
    assert_success "Corrupt files are handled gracefully"

    # Verify good file still processed
    assert_file_exists "$TEST_DIR/error-test-ocr/good.pdf"

    # Check log contains error
    if [ -f ocr-process.log ]; then
        assert_contains "ocr-process.log" "Failed corrupt.pdf"
    fi
}

# Test 7: Progress tracking and logging
test_progress_and_logging() {
    echo -e "\n${BLUE}=== Test 7: Progress Tracking and Logging ===${NC}"

    mkdir -p "$TEST_DIR/progress-test"
    cp in.png "$TEST_DIR/progress-test/file1.png"
    cp in.png "$TEST_DIR/progress-test/file2.png"
    cp in.png "$TEST_DIR/progress-test/file3.png"

    # Clear log
    rm -f ocr-process.log

    OUTPUT=$(./macocrpdf "$TEST_DIR/progress-test/" 2>&1)

    # Check progress display
    echo "$OUTPUT" | grep -q "Processing 1/3"
    assert_success "Progress display shows file count"

    echo "$OUTPUT" | grep -q "Processing 2/3"
    assert_success "Progress continues for each file"

    echo "$OUTPUT" | grep -q "=== OCR Processing Complete ==="
    assert_success "Summary report is displayed"

    # Check log file created
    assert_file_exists "ocr-process.log"

    # Check log contents
    assert_contains "ocr-process.log" "OCR Batch Processing Started"
    assert_contains "ocr-process.log" "Found 3 files to process"
    assert_contains "ocr-process.log" "Successfully processed: file1.png"
    assert_contains "ocr-process.log" "OCR Batch Processing Completed"
}

# Test 8: Mixed file types
test_mixed_file_types() {
    echo -e "\n${BLUE}=== Test 8: Mixed File Types (PNG, JPG, PDF) ===${NC}"

    mkdir -p "$TEST_DIR/mixed"
    cp in.png "$TEST_DIR/mixed/image.png"
    cp in.png "$TEST_DIR/mixed/photo.jpg"

    # Create a PDF with a text layer (will be skipped)
    ./macocrpdf in.png "$TEST_DIR/mixed/scan.pdf" > /dev/null 2>&1

    # Create README (should be ignored)
    echo "test" > "$TEST_DIR/mixed/README.md"

    OUTPUT=$(./macocrpdf "$TEST_DIR/mixed/" 2>&1)

    # Should find 3 files (png, jpg, pdf) and ignore .md
    echo "$OUTPUT" | grep -q "Found 3"
    assert_success "Correctly identifies supported file types"

    assert_file_exists "$TEST_DIR/mixed-ocr/image.pdf"
    assert_file_exists "$TEST_DIR/mixed-ocr/photo.pdf"

    # scan.pdf should be skipped (already has text layer)
    echo "$OUTPUT" | grep -q "Skipped.*1"
    assert_success "PDF with text layer is skipped"
}

# Test 9: Empty directory
test_empty_directory() {
    echo -e "\n${BLUE}=== Test 9: Empty Directory ===${NC}"

    mkdir -p "$TEST_DIR/empty"

    OUTPUT=$(./macocrpdf "$TEST_DIR/empty/" 2>&1)
    echo "$OUTPUT" | grep -q "No supported files found"
    assert_success "Empty directory handled gracefully"
}

# Test 10: Usage messages
test_usage_messages() {
    echo -e "\n${BLUE}=== Test 10: Usage Messages ===${NC}"

    OUTPUT=$(./macocrpdf 2>&1 || true)
    echo "$OUTPUT" | grep -q "Single file:"
    assert_success "Usage message shows single file mode"

    echo "$OUTPUT" | grep -q "Directory:"
    assert_success "Usage message shows directory mode"

    echo "$OUTPUT" | grep -F -q -- "--inplace"
    assert_success "Usage message mentions --inplace flag"
}

# Test 11: Debug mode
test_debug_mode() {
    echo -e "\n${BLUE}=== Test 11: Debug Mode ===${NC}"

    mkdir -p "$TEST_DIR/debug"
    cp in.png "$TEST_DIR/debug/test.png"

    OUTPUT=$(./macocrpdf "$TEST_DIR/debug/" --debug 2>&1)
    echo "$OUTPUT" | grep -q "Detected text:"
    assert_success "Debug mode shows OCR details"
}

# Test 12: Inplace mode with skipped files and subdirectories
test_inplace_with_skipped_files() {
    echo -e "\n${BLUE}=== Test 12: Inplace Mode - Skipped Files & Subdirs Preserved ===${NC}"

    mkdir -p "$TEST_DIR/inplace-skip/archive"
    cp in.png "$TEST_DIR/inplace-skip/new.png"

    # Create a PDF with text layer (will be skipped)
    ./macocrpdf in.png "$TEST_DIR/inplace-skip/existing.pdf" > /dev/null 2>&1

    # Create non-processable files
    echo "readme" > "$TEST_DIR/inplace-skip/README.md"
    echo "old stuff" > "$TEST_DIR/inplace-skip/archive/old.txt"

    OUTPUT=$(./macocrpdf "$TEST_DIR/inplace-skip/" --inplace 2>&1)

    # Verify backup contains ONLY processed files
    assert_dir_exists "$TEST_DIR/inplace-skip-source"
    assert_file_exists "$TEST_DIR/inplace-skip-source/new.png"
    assert_file_not_exists "$TEST_DIR/inplace-skip-source/existing.pdf"
    assert_file_not_exists "$TEST_DIR/inplace-skip-source/README.md"

    # Verify output contains ALL original files
    assert_file_exists "$TEST_DIR/inplace-skip/new.pdf"
    assert_file_exists "$TEST_DIR/inplace-skip/existing.pdf"
    assert_file_exists "$TEST_DIR/inplace-skip/README.md"
    assert_dir_exists "$TEST_DIR/inplace-skip/archive"
    assert_file_exists "$TEST_DIR/inplace-skip/archive/old.txt"

    # Verify the skipped file was reported
    echo "$OUTPUT" | grep -q "Skipped.*1"
    assert_success "Skipped file reported correctly"

    # Verify only processed file is in backup
    if [ -f "$TEST_DIR/inplace-skip-source/new.png" ] && [ ! -f "$TEST_DIR/inplace-skip-source/existing.pdf" ]; then
        echo -e "${GREEN}✓ PASS${NC}: Only processed files backed up, skipped files and subdirs stay in place"
        ((TESTS_PASSED++))
    else
        echo -e "${RED}✗ FAIL${NC}: Backup contains wrong files"
        ((TESTS_FAILED++))
    fi
}

# Test 13: Conflicting flags
test_conflicting_flags() {
    echo -e "\n${BLUE}=== Test 13: Conflicting Flags (output dir + --inplace) ===${NC}"

    mkdir -p "$TEST_DIR/conflict"
    cp in.png "$TEST_DIR/conflict/test.png"

    OUTPUT=$(./macocrpdf "$TEST_DIR/conflict/" /tmp/output/ --inplace 2>&1 || true)
    echo "$OUTPUT" | grep -q "Cannot use custom output directory with --inplace"
    assert_success "Error shown for conflicting flags"

    # Verify no processing occurred
    assert_file_not_exists "$TEST_DIR/conflict/test.pdf"
    assert_success "No processing occurred with conflicting flags"
}

# Test 14: Dot directory handling
test_dot_directory() {
    echo -e "\n${BLUE}=== Test 14: Dot Directory (.) Handling ===${NC}"

    # Test default mode with "."
    mkdir -p "$TEST_DIR/dottest"
    cp in.png "$TEST_DIR/dottest/file.png"

    OUTPUT=$(cd "$TEST_DIR/dottest" && ../../macocrpdf . 2>&1)

    # Should create dottest-ocr, not .-ocr
    assert_dir_exists "$TEST_DIR/dottest-ocr"
    assert_file_exists "$TEST_DIR/dottest-ocr/file.pdf"

    echo "$OUTPUT" | grep -q "Found 1"
    assert_success "Dot directory processed in default mode"

    # Test inplace mode with "."
    mkdir -p "$TEST_DIR/dottest2"
    cp in.png "$TEST_DIR/dottest2/file2.png"

    OUTPUT=$(cd "$TEST_DIR/dottest2" && ../../macocrpdf . --inplace 2>&1)

    # Should create dottest2-source, not .-source
    assert_dir_exists "$TEST_DIR/dottest2-source"
    assert_file_exists "$TEST_DIR/dottest2-source/file2.png"
    assert_file_exists "$TEST_DIR/dottest2/file2.pdf"

    echo "$OUTPUT" | grep -q "dottest2-source"
    assert_success "Dot directory uses actual directory name in inplace mode"
}

# Test 15: Relative output directory
test_relative_output_directory() {
    echo -e "\n${BLUE}=== Test 15: Relative Output Directory ===${NC}"

    mkdir -p "$TEST_DIR/reltest"
    cp in.png "$TEST_DIR/reltest/file.png"

    # Test with relative path like "../output"
    OUTPUT=$(cd "$TEST_DIR/reltest" && ../../macocrpdf . ../rel-out 2>&1)

    # Verify relative output directory was created and used
    assert_dir_exists "$TEST_DIR/rel-out"
    assert_file_exists "$TEST_DIR/rel-out/file.pdf"

    echo "$OUTPUT" | grep -q "Found 1"
    assert_success "Relative output directory works correctly"
}

# Test 16: Name conflicts between sources
test_name_conflicts() {
    echo -e "\n${BLUE}=== Test 16: Name Conflicts ===${NC}"

    mkdir -p "$TEST_DIR/names"
    cp in.png "$TEST_DIR/names/a.png"
    cp in.png "$TEST_DIR/names/b.png"
    cp in.png "$TEST_DIR/names/b.jpg"
    cp in.png "$TEST_DIR/names/c.png"
    ./macocrpdf in.png "$TEST_DIR/names/a.pdf" > /dev/null 2>&1

    # Clear log
    rm -f ocr-process.log

    # --redo-ocr so that a.pdf is processed too, not skipped
    OUTPUT=$(./macocrpdf "$TEST_DIR/names/" --redo-ocr 2>&1)
    assert_success "Directory with name conflicts is processed"

    # PDF source keeps its name, the image gets its full name
    assert_file_exists "$TEST_DIR/names-ocr/a.pdf"
    assert_file_exists "$TEST_DIR/names-ocr/a.png.pdf"

    # Images only: all of them get full names
    assert_file_exists "$TEST_DIR/names-ocr/b.png.pdf"
    assert_file_exists "$TEST_DIR/names-ocr/b.jpg.pdf"
    assert_file_not_exists "$TEST_DIR/names-ocr/b.pdf"

    # No conflict: name is unchanged
    assert_file_exists "$TEST_DIR/names-ocr/c.pdf"

    echo "$OUTPUT" | grep -q "Name conflict: output is named a.png.pdf"
    assert_success "Renamed output is reported"
    assert_contains "ocr-process.log" "Name conflict: output for a.png is named a.png.pdf"
}

# Test 17: Inplace mode must not overwrite a skipped PDF
test_inplace_name_conflict() {
    echo -e "\n${BLUE}=== Test 17: Inplace Mode - Name Conflict Keeps Originals ===${NC}"

    mkdir -p "$TEST_DIR/inplace-names"
    cp in.png "$TEST_DIR/inplace-names/a.png"

    # a.pdf has a text layer: it is skipped and stays in place without a backup
    ./macocrpdf in.png "$TEST_DIR/inplace-names/a.pdf" > /dev/null 2>&1
    cp "$TEST_DIR/inplace-names/a.pdf" "$TEST_DIR/a-original.pdf"

    ./macocrpdf "$TEST_DIR/inplace-names/" --inplace > /dev/null 2>&1
    assert_success "Inplace mode with name conflict completes"

    cmp -s "$TEST_DIR/a-original.pdf" "$TEST_DIR/inplace-names/a.pdf"
    assert_success "Skipped a.pdf is unchanged"

    assert_file_exists "$TEST_DIR/inplace-names/a.png.pdf"

    cmp -s in.png "$TEST_DIR/inplace-names-source/a.png"
    assert_success "Original a.png is in the backup"
}

# Test 18: Output must not be the input itself
test_output_same_as_input() {
    echo -e "\n${BLUE}=== Test 18: Output Same as Input ===${NC}"

    mkdir -p "$TEST_DIR/same"
    ./macocrpdf in.png "$TEST_DIR/same/a.pdf" > /dev/null 2>&1
    cp "$TEST_DIR/same/a.pdf" "$TEST_DIR/same-original.pdf"
    ln -s same "$TEST_DIR/same-link"

    local out
    for out in "$TEST_DIR/same" "$TEST_DIR/same/" "$TEST_DIR/same/../same/." "$TEST_DIR/same-link"; do
        OUTPUT=$(./macocrpdf "$TEST_DIR/same" "$out" --redo-ocr 2>&1)
        [ $? -eq 1 ]
        assert_success "Exit code 1 for output directory $out"
        echo "$OUTPUT" | grep -q -- "--inplace"
        assert_success "Error suggests --inplace"
    done

    ./macocrpdf "$TEST_DIR/same/a.pdf" "$TEST_DIR/same-link/a.pdf" --redo-ocr > /dev/null 2>&1
    [ $? -eq 1 ]
    assert_success "Exit code 1 when output file is the input file"

    cmp -s "$TEST_DIR/same-original.pdf" "$TEST_DIR/same/a.pdf"
    assert_success "Original a.pdf is unchanged"
}

# Create a PDF. Each page is "<width> <height> <rotation> <ink|blank|text|hidden> [<x> <y> [<crop box>]]":
# <x> <y> is the media box origin, <crop box> is "<x0> <y0> <x1> <y1>". "text" and "hidden" (invisible) pages have a text layer.
make_test_pdf() {
    python3 - "$@" <<'PY'
import sys

pages = [spec.split() for spec in sys.argv[2:]]
kids = " ".join("%d 0 R" % (3 + 2 * i) for i in range(len(pages)))
objects = ["<< /Type /Catalog /Pages 2 0 R >>",
           "<< /Type /Pages /Kids [%s] /Count %d >>" % (kids, len(pages))]
for i, (w, h, rotation, kind, *boxes) in enumerate(pages):
    w, h = int(w), int(h)
    x, y = map(int, boxes[:2] or (0, 0))
    crop = "/CropBox [%s] " % " ".join(boxes[2:]) if boxes[2:] else ""
    ink = {"ink": "%d %d %d %d re f" % (x + w // 4, y + h // 4, w // 2, h // 2),
           "text": "BT /F1 24 Tf %d %d Td (Hello world) Tj ET" % (x + 20, y + 20),
           "hidden": "BT 3 Tr /F1 24 Tf %d %d Td (Hello world) Tj ET" % (x + 20, y + 20)}.get(kind, "")
    objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [%d %d %d %d] %s/Rotate %s "
                   "/Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> "
                   "/Contents %d 0 R >>" % (x, y, x + w, y + h, crop, rotation, 4 + 2 * i))
    objects.append("<< /Length %d >>\nstream\n%s\nendstream" % (len(ink), ink))

data, offsets = "%PDF-1.4\n", []
for number, body in enumerate(objects, 1):
    offsets.append(len(data))
    data += "%d 0 obj\n%s\nendobj\n" % (number, body)
xref = len(data)
data += "xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
data += "".join("%010d 00000 n \n" % offset for offset in offsets)
data += "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)
open(sys.argv[1], "wb").write(data.encode("ascii"))
PY
}

# Make a PDF from make_test_pdf ask for a password: no password matches these keys
lock_pdf() {
    local key="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    sed "s|/Root 1 0 R|/Root 1 0 R /Encrypt << /Filter /Standard /V 1 /R 2 /O <$key> /U <$key> /P -4 >> /ID [<00> <00>]|" "$1" > "$2"
}

# Print one line per page: size as displayed (rotation applied), whether anything is drawn on it,
# and the crop box (x,y,width,height) if it differs from the media box
describe_pdf() {
    if [ ! -x "$TEST_DIR/describe-pdf" ]; then
        cat > "$TEST_DIR/describe-pdf.swift" <<'SWIFT'
import CoreGraphics
import Foundation

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let document = CGPDFDocument(url as CFURL) else { exit(1) }
for number in 1...max(document.numberOfPages, 1) {
    guard let page = document.page(at: number) else { exit(1) }
    let box = page.getBoxRect(.mediaBox)
    let side = 100
    guard let context = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
        let data = context.data
    else { exit(1) }
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    context.scaleBy(x: CGFloat(side) / box.width, y: CGFloat(side) / box.height)
    context.drawPDFPage(page)
    let pixels = data.bindMemory(to: UInt8.self, capacity: side * side)
    let hasInk = (0..<side * side).contains { pixels[$0] < 128 }
    let swapped = page.rotationAngle % 180 != 0
    let width = Int((swapped ? box.height : box.width).rounded())
    let height = Int((swapped ? box.width : box.height).rounded())
    let crop = page.getBoxRect(.cropBox)
    let cropText = [crop.minX, crop.minY, crop.width, crop.height].map { String(Int($0.rounded())) }.joined(separator: ",")
    print("\(width)x\(height) \(hasInk ? "ink" : "blank")\(crop == box ? "" : " crop \(cropText)")")
}
SWIFT
        swiftc "$TEST_DIR/describe-pdf.swift" -o "$TEST_DIR/describe-pdf" || return 1
    fi
    "$TEST_DIR/describe-pdf" "$1"
}

# Test 19: Every page of a PDF is kept
test_multipage_pdf() {
    echo -e "\n${BLUE}=== Test 19: Multi-page PDF Keeps All Pages ===${NC}"

    mkdir -p "$TEST_DIR/pages"
    make_test_pdf "$TEST_DIR/pages/in.pdf" "300 400 0 ink" "320 420 90 ink" "340 440 0 blank" "360 460 180 ink" "380 480 270 ink"
    assert_success "Multi-page sample is created"

    # Pages without any text are not an error
    OUTPUT=$(./macocrpdf "$TEST_DIR/pages/in.pdf" "$TEST_DIR/pages/out.pdf" 2>&1)
    assert_success "Multi-page PDF is processed"

    EXPECTED=$(printf '300x400 ink\n420x320 ink\n340x440 blank\n360x460 ink\n480x380 ink')
    [ "$(describe_pdf "$TEST_DIR/pages/out.pdf")" = "$EXPECTED" ]
    assert_success "Page count, order, sizes and content are kept"

    ! echo "$OUTPUT" | grep -q "Warning"
    assert_success "No warnings for pages without text"
}

# Test 20: A page that cannot be rendered for OCR is kept without a text layer
test_unrenderable_page() {
    echo -e "\n${BLUE}=== Test 20: Unrenderable Page Is Kept and Reported ===${NC}"

    # The bitmap for a page this big does not fit in the address space
    local huge="10000000 10000000 0 ink"
    mkdir -p "$TEST_DIR/unrenderable"
    make_test_pdf "$TEST_DIR/unrenderable/partial.pdf" "300 400 0 ink" "$huge" "320 420 0 ink"
    make_test_pdf "$TEST_DIR/huge.pdf" "$huge"

    # Clear log
    rm -f ocr-process.log

    OUTPUT=$(./macocrpdf "$TEST_DIR/unrenderable/" 2>&1)
    assert_success "Exit code 0 when only some pages are not recognized"

    EXPECTED=$(printf '300x400 ink\n10000000x10000000 ink\n320x420 ink')
    [ "$(describe_pdf "$TEST_DIR/unrenderable-ocr/partial.pdf")" = "$EXPECTED" ]
    assert_success "Unrenderable page is kept in its place"

    echo "$OUTPUT" | grep -q "Warning: Page 2 was not recognized: "
    assert_success "Page number and reason are printed without --debug"
    echo "$OUTPUT" | grep -q "partial.pdf: page(s) 2"
    assert_success "Summary lists the unrecognized page"
    assert_contains "ocr-process.log" "Warning: partial.pdf: page 2 was not recognized: "

    ./macocrpdf "$TEST_DIR/huge.pdf" "$TEST_DIR/huge-out.pdf" > /dev/null 2>&1
    [ $? -eq 1 ]
    assert_success "Exit code 1 when no page could be recognized"
    assert_file_not_exists "$TEST_DIR/huge-out.pdf"
}

# Test 21: Arguments. A PDF with a text layer is skipped, so there is no OCR here
test_arguments() {
    echo -e "\n${BLUE}=== Test 21: Arguments ===${NC}"

    local dir="$TEST_DIR/args"
    mkdir -p "$dir"
    make_test_pdf "$dir/-text.pdf" "300 400 0 text"

    local flag
    for flag in --help -h; do
        OUTPUT=$(./macocrpdf "$flag" 2>&1)
        assert_success "Exit code 0 for $flag"
        echo "$OUTPUT" | grep -q "Single file:"
        assert_success "Usage is shown for $flag"
    done

    ./macocrpdf > /dev/null 2>&1
    [ $? -eq 1 ]
    assert_success "Exit code 1 without arguments"

    OUTPUT=$(./macocrpdf "$dir" --recursiv 2>&1)
    [ $? -eq 1 ]
    assert_success "Exit code 1 for an unknown option"
    echo "$OUTPUT" | grep -q -- "Unknown option '--recursiv'"
    assert_success "Unknown option is named"

    OUTPUT=$(./macocrpdf "$dir" "$TEST_DIR/args-out" extra 2>&1)
    [ $? -eq 1 ]
    assert_success "Exit code 1 for an extra argument"
    echo "$OUTPUT" | grep -q "Unexpected argument 'extra'"
    assert_success "Extra argument is named"

    OUTPUT=$(./macocrpdf --inplace "$dir" --debug "$TEST_DIR/args-out" 2>&1)
    [ $? -eq 1 ]
    assert_success "Exit code 1 for --inplace with an output directory in any order"
    echo "$OUTPUT" | grep -q "Cannot use custom output directory with --inplace"
    assert_success "Conflict is explained"

    # Nothing was processed so far
    assert_not_exists "$TEST_DIR/args-out"
    assert_not_exists "$TEST_DIR/args-ocr"

    ./macocrpdf --debug "$dir" --recursive "$TEST_DIR/args-out" > /dev/null 2>&1
    assert_success "Options before and between paths are accepted"
    assert_dir_exists "$TEST_DIR/args-out"
    assert_not_exists "$TEST_DIR/args-ocr"

    OUTPUT=$(cd "$dir" && ../../macocrpdf -- -text.pdf 2>&1)
    assert_success "File name starting with a dash is accepted after --"
    echo "$OUTPUT" | grep -q "already has a text layer"
    assert_success "The file after -- is read"

    OUTPUT=$(./macocrpdf "$dir/-text.pdf" --recursive 2>&1)
    [ $? -eq 1 ]
    assert_success "Exit code 1 for a single file with --recursive"
    echo "$OUTPUT" | grep -q -- "Error: --recursive"
    assert_success "Error names --recursive"
}

# Test 22: Inplace mode returns the original if processing fails
test_inplace_failure() {
    echo -e "\n${BLUE}=== Test 22: Inplace Mode - Originals Return After a Failure ===${NC}"

    local dir="$TEST_DIR/inplace-fail"
    mkdir -p "$dir/sub"
    echo "not a pdf" > "$dir/bad.pdf"
    echo "not an image" > "$dir/sub/bad.png"
    make_test_pdf "$TEST_DIR/unlocked.pdf" "300 400 0 ink"
    lock_pdf "$TEST_DIR/unlocked.pdf" "$dir/locked.pdf"
    cp -R "$dir" "$TEST_DIR/inplace-fail-copy"

    OUTPUT=$(./macocrpdf "$dir" --inplace -r 2>&1)
    [ $? -eq 2 ]
    assert_success "Exit code 2 when files fail"
    echo "$OUTPUT" | grep -q "locked.pdf: .*password-protected"
    assert_success "Password-protected PDF is reported"
    diff -r "$TEST_DIR/inplace-fail-copy" "$dir"
    assert_success "All originals are back, nothing is added"
    assert_not_exists "$dir-source"

    # A file that cannot be moved stays where it is
    rm -rf "$dir/sub" "$dir/locked.pdf"
    chmod 555 "$dir"
    ./macocrpdf "$dir" --inplace > /dev/null 2>&1
    [ $? -eq 2 ]
    assert_success "Exit code 2 when a file cannot be moved"
    chmod 755 "$dir"
    assert_file_exists "$dir/bad.pdf"
    assert_not_exists "$dir-source"
}

# Test 23: Inplace mode creates the backup directory only for moved files
test_inplace_no_empty_backup() {
    echo -e "\n${BLUE}=== Test 23: Inplace Mode - No Empty Backup ===${NC}"

    # "folder.pdf" is a directory, not a file to process
    mkdir -p "$TEST_DIR/nothing/folder.pdf"
    ./macocrpdf "$TEST_DIR/nothing" --inplace 2>&1 | grep -q "No supported files found"
    assert_success "Directory named like a PDF is not taken for a file"
    assert_dir_exists "$TEST_DIR/nothing/folder.pdf"
    assert_not_exists "$TEST_DIR/nothing-source"

    make_test_pdf "$TEST_DIR/nothing/text.pdf" "300 400 0 text"
    ./macocrpdf "$TEST_DIR/nothing" --inplace 2>&1 | grep -q "Skipped: *1 "
    assert_success "Second run is not blocked by the first one"
    assert_not_exists "$TEST_DIR/nothing-source"

    mkdir "$TEST_DIR/nothing-source"
    OUTPUT=$(./macocrpdf "$TEST_DIR/nothing" --inplace 2>&1)
    [ $? -eq 1 ]
    assert_success "Exit code 1 when the backup directory already exists"
    echo "$OUTPUT" | grep -q "Backup directory already exists"
    assert_success "Existing backup directory is reported"
    assert_dir_exists "$TEST_DIR/nothing-source"
}

# Test 24: Unusable output directory
test_unusable_output_directory() {
    echo -e "\n${BLUE}=== Test 24: Unusable Output Directory ===${NC}"

    mkdir -p "$TEST_DIR/no-output"
    make_test_pdf "$TEST_DIR/no-output/text.pdf" "300 400 0 text"
    echo "file" > "$TEST_DIR/plain-file"

    local out
    for out in "$TEST_DIR/plain-file" "$TEST_DIR/plain-file/out"; do
        ./macocrpdf "$TEST_DIR/no-output" "$out" > /dev/null 2>&1
        [ $? -eq 1 ]
        assert_success "Exit code 1 for output directory $out"
    done
}

# Test 25: Default output name of a single file
test_single_file_default_name() {
    echo -e "\n${BLUE}=== Test 25: Single File - Default Output Name ===${NC}"

    local dir="$TEST_DIR/single-names"
    mkdir -p "$dir"
    make_test_pdf "$dir/a.pdf" "300 400 0 blank"
    cp in.png "$dir/A.png"
    cp in.png "$dir/b.png"

    local file
    for file in a.pdf A.png A.png b.png; do
        ./macocrpdf "$dir/$file" > /dev/null 2>&1
        assert_success "$file is processed"
    done

    [ "$(ls "$dir" | LC_ALL=C sort | tr '\n' ' ')" = "A.png A.png_ocr.pdf a.pdf a_ocr.pdf b.png b_ocr.pdf " ]
    assert_success "Results do not overwrite each other, a repeated run reuses its name"
}

# Test 26: Password-protected PDF
test_locked_pdf() {
    echo -e "\n${BLUE}=== Test 26: Password-protected PDF ===${NC}"

    make_test_pdf "$TEST_DIR/open.pdf" "300 400 0 text"
    lock_pdf "$TEST_DIR/open.pdf" "$TEST_DIR/locked.pdf"

    OUTPUT=$(./macocrpdf "$TEST_DIR/locked.pdf" "$TEST_DIR/locked-out.pdf" 2>&1)
    [ $? -eq 1 ]
    assert_success "Exit code 1 for a password-protected PDF"
    echo "$OUTPUT" | grep -q "password-protected"
    assert_success "The reason is named"
    assert_file_not_exists "$TEST_DIR/locked-out.pdf"
}

# Test 27: Media box origin and crop box
test_page_boxes() {
    echo -e "\n${BLUE}=== Test 27: Media Box Origin and Crop Box ===${NC}"

    # Content of a page with a lost origin would be drawn outside the page.
    # The crop box cuts 10 from the left, 20 from the bottom, 30 from the right, 40 from the top
    local origin="1000 -2000" crop="1010 -1980 1270 -1640"
    make_test_pdf "$TEST_DIR/boxes.pdf" "300 400 0 ink $origin" \
        "300 400 0 ink $origin $crop" "300 400 90 ink $origin $crop" \
        "300 400 180 ink $origin $crop" "300 400 270 ink $origin $crop"

    ./macocrpdf "$TEST_DIR/boxes.pdf" "$TEST_DIR/boxes-out.pdf" > /dev/null 2>&1
    assert_success "PDF with page boxes is processed"

    EXPECTED=$(printf '300x400 ink\n300x400 ink crop 10,20,260,340\n400x300 ink crop 20,30,340,260\n300x400 ink crop 30,40,260,340\n400x300 ink crop 40,10,340,260')
    [ "$(describe_pdf "$TEST_DIR/boxes-out.pdf")" = "$EXPECTED" ]
    assert_success "Content is in place and margins stay cropped for every rotation"
}

# Test 28: Inplace mode for one PDF. The samples have no text; only the three successful runs do OCR
test_single_file_inplace() {
    echo -e "\n${BLUE}=== Test 28: Single File - Inplace Mode ===${NC}"

    local dir="$TEST_DIR/single-inplace" sample="$TEST_DIR/sample.pdf" text="$TEST_DIR/text.pdf"
    mkdir -p "$dir"
    make_test_pdf "$sample" "300 400 0 ink" "320 420 0 blank"
    make_test_pdf "$text" "300 400 0 text"

    # Success
    cp "$sample" "$dir/scan.pdf"
    chmod 640 "$dir/scan.pdf"
    OUTPUT=$(./macocrpdf "$dir/scan.pdf" --inplace 2>&1)
    assert_success "PDF is replaced"
    echo "$OUTPUT" | grep -q "Saved to .*/scan.pdf, original kept as .*/scan.pdf.bak"
    assert_success "Message names the result and the backup"
    cmp "$sample" "$dir/scan.pdf.bak"
    assert_success "Backup is the original"
    [ "$(describe_pdf "$dir/scan.pdf")" = "$(printf '300x400 ink\n320x420 blank')" ]
    assert_success "Result has all pages"
    ! cmp -s "$sample" "$dir/scan.pdf"
    assert_success "Result is not the original"
    [ "$(ls -l "$dir/scan.pdf" | cut -c1-10)" = "-rw-r-----" ]
    assert_success "Permissions are kept"
    [ "$(ls -A "$dir" | LC_ALL=C sort | tr '\n' ' ')" = "scan.pdf scan.pdf.bak " ]
    assert_success "No other files are left"

    # Symlink: its target is replaced
    mkdir "$dir/target"
    cp "$sample" "$dir/target/real.pdf"
    ln -s target/real.pdf "$dir/link.pdf"
    ./macocrpdf --inplace "$dir/link.pdf" > /dev/null 2>&1
    assert_success "PDF behind a symlink is replaced"
    [ "$(readlink "$dir/link.pdf")" = "target/real.pdf" ]
    assert_success "Symlink is still a symlink"
    cmp "$sample" "$dir/target/real.pdf.bak"
    assert_success "Backup is next to the target"
    assert_not_exists "$dir/link.pdf.bak"

    # Text layer: skipped unless --redo-ocr is given
    mkdir "$dir/text"
    cp "$text" "$dir/text/text.pdf"
    OUTPUT=$(./macocrpdf "$dir/text/text.pdf" --inplace 2>&1)
    assert_success "Exit code 0 for a PDF with a text layer"
    echo "$OUTPUT" | grep -q "already has a text layer"
    assert_success "Skip is reported"
    cmp "$text" "$dir/text/text.pdf"
    assert_success "Skipped PDF is unchanged"
    [ "$(ls -A "$dir/text")" = "text.pdf" ]
    assert_success "Nothing is created for a skipped PDF"
    ./macocrpdf "$dir/text/text.pdf" --inplace --redo-ocr > /dev/null 2>&1
    assert_success "PDF with a text layer is replaced with --redo-ocr"
    cmp "$text" "$dir/text/text.pdf.bak"
    assert_success "Its original is in the backup"

    # Everything below must fail and change nothing
    local bad="$TEST_DIR/single-inplace-bad"
    mkdir "$bad"
    cp "$sample" "$bad/taken.pdf"
    echo "old backup" > "$bad/taken.pdf.bak"
    cp "$sample" "$bad/broken-link.pdf"
    ln -s missing "$bad/broken-link.pdf.bak"
    echo "not a pdf" > "$bad/corrupt.pdf"
    cp in.png "$bad/image.png"
    ls -lA "$bad" > "$TEST_DIR/bad-before.txt"

    local file expected
    while read -r file expected; do
        OUTPUT=$(./macocrpdf "$bad/$file" --inplace 2>&1)
        [ $? -eq 1 ]
        assert_success "Exit code 1 for $file"
        echo "$OUTPUT" | grep -q "$expected"
        assert_success "Error for $file: $expected"
    done <<'CASES'
taken.pdf Backup already exists
broken-link.pdf Backup already exists
corrupt.pdf Unable to load
image.png works only with PDF files
CASES

    OUTPUT=$(./macocrpdf "$bad/corrupt.pdf" "$bad/out.pdf" --inplace 2>&1)
    [ $? -eq 1 ]
    assert_success "Exit code 1 for --inplace with an output file"
    echo "$OUTPUT" | grep -q "Cannot use custom output file with --inplace"
    assert_success "Conflict is explained"

    ls -lA "$bad" | diff "$TEST_DIR/bad-before.txt" -
    assert_success "No files are added, removed or replaced after errors"
    cmp "$sample" "$bad/taken.pdf" && [ "$(cat "$bad/taken.pdf.bak")" = "old backup" ] \
        && cmp "$sample" "$bad/broken-link.pdf" && [ "$(cat "$bad/corrupt.pdf")" = "not a pdf" ] && cmp in.png "$bad/image.png"
    assert_success "Contents are unchanged after errors"
}

# Print the text of every page on its own line
pdf_text() {
    if [ ! -x "$TEST_DIR/pdf-text" ]; then
        cat > "$TEST_DIR/pdf-text.swift" <<'SWIFT'
import Foundation
import PDFKit

guard let document = PDFDocument(url: URL(fileURLWithPath: CommandLine.arguments[1])) else { exit(1) }
for index in 0..<document.pageCount {
    let words = (document.page(at: index)?.string ?? "").split(whereSeparator: { $0.isWhitespace })
    print("\(index + 1): \(words.joined(separator: " "))")
}
SWIFT
        swiftc "$TEST_DIR/pdf-text.swift" -o "$TEST_DIR/pdf-text" || return 1
    fi
    "$TEST_DIR/pdf-text" "$1"
}

# Test 29: --redo-ocr replaces the old text layer
test_redo_ocr() {
    echo -e "\n${BLUE}=== Test 29: Redo OCR Replaces the Old Text Layer ===${NC}"

    local dir="$TEST_DIR/redo" length first_length size first_size file
    mkdir -p "$dir"
    ./macocrpdf in.png "$dir/0.pdf" > /dev/null 2>&1
    first_length=$(pdf_text "$dir/0.pdf" | wc -c)
    first_size=$(wc -c < "$dir/0.pdf")
    [ "$first_length" -gt 100 ]
    assert_success "Sample has a text layer"

    for file in 1 2; do
        ./macocrpdf "$dir/$((file - 1)).pdf" "$dir/$file.pdf" --redo-ocr > /dev/null 2>&1
        assert_success "Run $file with --redo-ocr completes"
        # Recognition of the rendered page may differ a little; a doubled layer is twice as long
        length=$(pdf_text "$dir/$file.pdf" | wc -c)
        [ "$length" -gt $((first_length * 7 / 10)) ] && [ "$length" -lt $((first_length * 13 / 10)) ]
        assert_success "Text is not doubled or lost after run $file ($length characters, was $first_length)"
        [ "$(describe_pdf "$dir/$file.pdf")" = "$(describe_pdf "$dir/0.pdf")" ] && grep -a -q "/Subtype */Image" "$dir/$file.pdf"
        assert_success "Page size and image are kept after run $file"
        size=$(wc -c < "$dir/$file.pdf")
        [ "$size" -lt $((first_size * 12 / 10)) ]
        assert_success "File does not grow after run $file ($size bytes, was $first_size)"
    done

    # Visible text stays once; invisible text goes away, except on page 4, which cannot be rendered for OCR
    mkdir "$dir/mixed"
    make_test_pdf "$dir/mixed/a.pdf" "300 400 0 text" "320 420 90 blank" "320 420 0 text 100 -200" \
        "10000000 10000000 0 hidden" "300 400 0 hidden"
    OUTPUT=$(./macocrpdf "$dir/mixed" "$dir/mixed-out" --redo-ocr 2>&1)
    assert_success "PDF with visible and invisible text is processed"
    [ "$(pdf_text "$dir/mixed-out/a.pdf")" = "$(printf '1: Hello world\n2: \n3: Hello world\n4: Hello world\n5: ')" ]
    assert_success "Visible text is not repeated, old invisible text is kept only without a replacement"
    [ "$(describe_pdf "$dir/mixed-out/a.pdf")" = "$(printf '300x400 ink\n420x320 blank\n320x420 ink\n10000000x10000000 blank\n300x400 blank')" ]
    assert_success "Page count, order, sizes and content are kept"
    echo "$OUTPUT" | grep -q "a.pdf: page(s) 4" && ! echo "$OUTPUT" | grep -q "Low Quality"
    assert_success "Only the page without new text is reported"
}

# Run all tests
main() {
    echo -e "${BLUE}╔════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║  macOCRmyPDF Batch Processing Test Suite  ║${NC}"
    echo -e "${BLUE}╚════════════════════════════════════════════╝${NC}"

    setup

    test_single_file_mode
    test_directory_default_mode
    test_directory_custom_output
    test_inplace_mode
    test_skip_existing_text_layer
    test_error_handling
    test_progress_and_logging
    test_mixed_file_types
    test_empty_directory
    test_usage_messages
    test_debug_mode
    test_inplace_with_skipped_files
    test_conflicting_flags
    test_dot_directory
    test_relative_output_directory
    test_name_conflicts
    test_inplace_name_conflict
    test_output_same_as_input
    test_multipage_pdf
    test_unrenderable_page
    test_arguments
    test_inplace_failure
    test_inplace_no_empty_backup
    test_unusable_output_directory
    test_single_file_default_name
    test_locked_pdf
    test_page_boxes
    test_single_file_inplace
    test_redo_ocr

    # Summary
    echo -e "\n${BLUE}╔════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║             Test Summary                   ║${NC}"
    echo -e "${BLUE}╚════════════════════════════════════════════╝${NC}"
    echo -e "${GREEN}Passed: $TESTS_PASSED${NC}"
    echo -e "${RED}Failed: $TESTS_FAILED${NC}"

    if [ $TESTS_FAILED -eq 0 ]; then
        echo -e "\n${GREEN}✓ All tests passed!${NC}\n"
        exit 0
    else
        echo -e "\n${RED}✗ Some tests failed!${NC}\n"
        exit 1
    fi
}

# Trap to ensure cleanup on exit
trap cleanup EXIT

main
