// Reads and writes the binary artifacts the Ruby checks cannot read themselves:
// the text, metadata and links of a PDF, and the content of a QR code.
//
// Run as a single source file, so the build needs no Java project of its own:
//
//   java -cp <pdfbox and zxing jars> scripts/BinaryArtifacts.java <mode> ...
//
// The classpath is resolved by Gradle (configuration `binaryArtifactTools`).
//
// Modes:
//
//   inspect-pdf <file>...  one line per finding: <index>\t<scope>\t<base64 UTF-8>
//   decode-qr <file>...    one line per image:   <index>\tqr\t<base64 UTF-8>,
//                          or <index>\tnone\t when the image holds no QR code
//
// PNG only, no SVG: a QR code drawn as SVG paths is text that a text search
// reads past, and only an image the check can decode is an image it checks.
//   encode-qr <png>         reads the payload from stdin and writes a QR code as PNG
//
// Content is base64-encoded so any text survives the line format. A file that
// cannot be read yields <index>\terror\t<base64 exception class>, never the
// exception message: a message may quote the content it failed on, and the
// content is what the caller must not print.
//
// The payload of encode-qr is read from stdin rather than from an argument,
// because an argument is visible in the process list.

import com.google.zxing.BarcodeFormat;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.EncodeHintType;
import com.google.zxing.NotFoundException;
import com.google.zxing.RGBLuminanceSource;
import com.google.zxing.WriterException;
import com.google.zxing.common.BitMatrix;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;
import com.google.zxing.qrcode.QRCodeWriter;
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel;
import org.apache.pdfbox.Loader;
import org.apache.pdfbox.cos.COSName;
import org.apache.pdfbox.pdmodel.PDDocument;
import org.apache.pdfbox.pdmodel.PDDocumentInformation;
import org.apache.pdfbox.pdmodel.PDPage;
import org.apache.pdfbox.pdmodel.common.PDMetadata;
import org.apache.pdfbox.pdmodel.interactive.action.PDAction;
import org.apache.pdfbox.pdmodel.interactive.action.PDActionURI;
import org.apache.pdfbox.pdmodel.interactive.annotation.PDAnnotation;
import org.apache.pdfbox.pdmodel.interactive.annotation.PDAnnotationLink;
import org.apache.pdfbox.pdmodel.interactive.documentnavigation.outline.PDOutlineItem;
import org.apache.pdfbox.pdmodel.interactive.documentnavigation.outline.PDOutlineNode;
import org.apache.pdfbox.pdmodel.interactive.form.PDAcroForm;
import org.apache.pdfbox.pdmodel.interactive.form.PDField;
import org.apache.pdfbox.text.PDFTextStripper;

import javax.imageio.ImageIO;
import java.awt.image.BufferedImage;
import java.io.File;
import java.io.IOException;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Base64;
import java.util.EnumMap;
import java.util.Map;

public class BinaryArtifacts {

    private static final PrintStream OUT = new PrintStream(System.out, true, StandardCharsets.UTF_8);

    public static void main(String[] args) throws Exception {
        if (args.length < 1) {
            usage();
        }
        switch (args[0]) {
            case "inspect-pdf" -> eachFile(args, BinaryArtifacts::inspectPdf);
            case "decode-qr" -> eachFile(args, BinaryArtifacts::decodeQr);
            case "encode-qr" -> encodeQr(args);
            default -> usage();
        }
    }

    private static void usage() {
        System.err.println("usage: BinaryArtifacts inspect-pdf|decode-qr <file>... | encode-qr <png>");
        System.exit(64);
    }

    interface FileAction {
        void run(int index, File file) throws Exception;
    }

    private static void eachFile(String[] args, FileAction action) {
        for (int i = 1; i < args.length; i++) {
            int index = i - 1;
            try {
                action.run(index, new File(args[i]));
            } catch (Exception | LinkageError e) {
                emit(index, "error", e.getClass().getSimpleName());
            }
        }
    }

    private static void emit(int index, String scope, String content) {
        String encoded = Base64.getEncoder().encodeToString((content == null ? "" : content).getBytes(StandardCharsets.UTF_8));
        OUT.println(index + "\t" + scope + "\t" + encoded);
    }

    // --- PDF ---------------------------------------------------------------

    private static void inspectPdf(int index, File file) throws IOException {
        try (PDDocument document = Loader.loadPDF(file)) {
            // An attachment is a file of its own inside the PDF. Reading it would
            // mean a second inspector for every format it could have, so it is
            // reported as something this check cannot read, and the caller fails.
            if (document.getDocumentCatalog().getNames() != null
                    && document.getDocumentCatalog().getNames().getEmbeddedFiles() != null) {
                emit(index, "error", "EmbeddedFiles");
                return;
            }

            emit(index, "text", new PDFTextStripper().getText(document));

            PDDocumentInformation info = document.getDocumentInformation();
            StringBuilder metadata = new StringBuilder();
            for (String key : info.getMetadataKeys()) {
                Object value = info.getCOSObject().getDictionaryObject(COSName.getPDFName(key));
                metadata.append(key).append(": ").append(info.getCustomMetadataValue(key) != null
                        ? info.getCustomMetadataValue(key) : String.valueOf(value)).append('\n');
            }
            PDMetadata xmp = document.getDocumentCatalog().getMetadata();
            if (xmp != null) {
                metadata.append(new String(xmp.toByteArray(), StandardCharsets.UTF_8)).append('\n');
            }
            emit(index, "metadata", metadata.toString());

            StringBuilder links = new StringBuilder();
            for (PDPage page : document.getPages()) {
                for (PDAnnotation annotation : page.getAnnotations()) {
                    if (annotation.getContents() != null) {
                        links.append(annotation.getContents()).append('\n');
                    }
                    if (annotation instanceof PDAnnotationLink link) {
                        PDAction action = link.getAction();
                        if (action instanceof PDActionURI uri && uri.getURI() != null) {
                            links.append(uri.getURI()).append('\n');
                        }
                    }
                }
            }
            emit(index, "links", links.toString());

            StringBuilder outline = new StringBuilder();
            if (document.getDocumentCatalog().getDocumentOutline() != null) {
                appendOutline(document.getDocumentCatalog().getDocumentOutline(), outline);
            }
            PDAcroForm form = document.getDocumentCatalog().getAcroForm();
            if (form != null) {
                for (PDField field : form.getFieldTree()) {
                    outline.append(field.getFullyQualifiedName()).append(": ").append(field.getValueAsString()).append('\n');
                }
            }
            emit(index, "outline", outline.toString());
        }
    }

    private static void appendOutline(PDOutlineNode node, StringBuilder out) {
        for (PDOutlineItem item : node.children()) {
            out.append(item.getTitle()).append('\n');
            appendOutline(item, out);
        }
    }

    // --- QR code -----------------------------------------------------------

    private static void decodeQr(int index, File file) throws IOException {
        BufferedImage image = ImageIO.read(file);
        if (image == null) {
            emit(index, "error", "UnreadableImage");
            return;
        }
        int[] pixels = image.getRGB(0, 0, image.getWidth(), image.getHeight(), null, 0, image.getWidth());
        // A transparent pixel reads as black once its alpha is dropped, which
        // turns a QR code on a transparent background into a black square.
        for (int i = 0; i < pixels.length; i++) {
            if ((pixels[i] >>> 24) < 128) {
                pixels[i] = 0xFFFFFFFF;
            }
        }
        RGBLuminanceSource source = new RGBLuminanceSource(image.getWidth(), image.getHeight(), pixels);
        Map<DecodeHintType, Object> hints = new EnumMap<>(DecodeHintType.class);
        hints.put(DecodeHintType.TRY_HARDER, Boolean.TRUE);
        try {
            String text = new QRCodeReader().decode(new BinaryBitmap(new HybridBinarizer(source)), hints).getText();
            emit(index, "qr", text);
        } catch (NotFoundException e) {
            emit(index, "none", "");
        } catch (Exception e) {
            emit(index, "none", "");
        }
    }

    private static void encodeQr(String[] args) throws IOException {
        if (args.length != 2) {
            usage();
        }
        String payload = new String(System.in.readAllBytes(), StandardCharsets.UTF_8);
        if (payload.isEmpty()) {
            System.err.println("encode-qr: the payload on stdin is empty");
            System.exit(65);
        }

        Map<EncodeHintType, Object> hints = new EnumMap<>(EncodeHintType.class);
        hints.put(EncodeHintType.CHARACTER_SET, "UTF-8");
        hints.put(EncodeHintType.ERROR_CORRECTION, ErrorCorrectionLevel.M);
        hints.put(EncodeHintType.MARGIN, 4);

        BitMatrix matrix;
        try {
            // Size 0 yields one pixel per module, which is the matrix itself.
            matrix = new QRCodeWriter().encode(payload, BarcodeFormat.QR_CODE, 0, 0, hints);
        } catch (WriterException e) {
            // The only writer failure for a valid payload is its size. Said in
            // words, because the alternative is an empty or truncated code.
            System.err.println("encode-qr: the payload of " + payload.getBytes(StandardCharsets.UTF_8).length
                    + " bytes does not fit into a QR code (error correction M); shorten it");
            System.exit(66);
            return;
        }

        writePng(matrix, Path.of(args[1]));
    }

    // 10 pixels per module: large enough for a signature or a slide, small
    // enough to stay a few kilobytes.
    private static final int SCALE = 10;

    private static void writePng(BitMatrix matrix, Path target) throws IOException {
        int size = matrix.getWidth() * SCALE;
        BufferedImage image = new BufferedImage(size, size, BufferedImage.TYPE_BYTE_BINARY);
        for (int y = 0; y < size; y++) {
            for (int x = 0; x < size; x++) {
                image.setRGB(x, y, matrix.get(x / SCALE, y / SCALE) ? 0xFF000000 : 0xFFFFFFFF);
            }
        }
        Files.createDirectories(target.toAbsolutePath().getParent());
        if (!ImageIO.write(image, "png", target.toFile())) {
            throw new IOException("no PNG writer");
        }
    }
}
