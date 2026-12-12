# PDF text extraction (PyMuPDF via PyCall), used by latex_extraction.jl's
# PDF fallback. The old keyword-search README report (report-readme.md) was
# removed: superseded by JPE.jl's LLM README review (Stage R).

"""
    get_pdf_text(src::String) -> String

Extract text from a PDF file via PyMuPDF (`pymupdf`, imported as `pymupdf` --
not the deprecated `fitz` alias), called through `PyCall`. Returns the
concatenated per-page text, in reading order, joined by newlines.

PyMuPDF is used instead of PDFIO.jl because its text extraction is
layout-aware: on two-column academic PDFs, PDFIO frequently interleaves the
two columns mid-sentence, while PyMuPDF's `get_text("text")` follows the
page's actual reading order.
"""
function get_pdf_text(src::String)
    isfile(src) || error("PDF file not found: $src")
    pymupdf = pyimport("pymupdf")
    doc = pymupdf.open(src)
    try
        return join((doc.load_page(i).get_text("text") for i in 0:(length(doc) - 1)), "\n")
    finally
        doc.close()
    end
end
