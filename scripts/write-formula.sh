#!/bin/bash
# Writes Formula/macocrpdf.rb for a release. The release workflow runs this; don't edit the formula by hand.
set -euo pipefail

VERSION="${1:?usage: write-formula.sh <version> <sha256>}"
SHA256="${2:?usage: write-formula.sh <version> <sha256>}"
# Both values end up in Ruby code that runs on users' machines.
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Bad version: $VERSION" >&2; exit 1; }
[[ "$SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "Bad sha256: $SHA256" >&2; exit 1; }

cd "$(dirname "$0")/.."
mkdir -p Formula
cat > Formula/macocrpdf.rb <<FORMULA
class Macocrpdf < Formula
  desc "Add an invisible, searchable OCR text layer to PDFs and images"
  homepage "https://github.com/artemc/macOCRmyPDF"
  url "https://github.com/artemc/macOCRmyPDF/releases/download/v$VERSION/macocrpdf-$VERSION-macos-universal.tar.gz"
  version "$VERSION"
  sha256 "$SHA256"
  license "MIT"

  depends_on macos: :monterey

  def install
    bin.install "macocrpdf"
  end

  test do
    assert_match "Usage:", shell_output("#{bin}/macocrpdf --help")
  end
end
FORMULA
