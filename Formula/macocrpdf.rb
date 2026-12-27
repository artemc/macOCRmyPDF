class Macocrpdf < Formula
  desc "Add an invisible, searchable OCR text layer to PDFs and images"
  homepage "https://github.com/artemc/macOCRmyPDF"
  url "https://github.com/artemc/macOCRmyPDF/releases/download/v1.0.0/macocrpdf-1.0.0-macos-universal.tar.gz"
  version "1.0.0"
  sha256 "85587dfa6dde5ca92fdb39879a844fa554c556c17ace9284d486ebea0a698887"
  license "MIT"

  depends_on macos: :monterey

  def install
    bin.install "macocrpdf"
  end

  test do
    assert_match "Usage:", shell_output("#{bin}/macocrpdf --help")
  end
end
