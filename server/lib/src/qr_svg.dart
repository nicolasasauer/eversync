import 'package:qr/qr.dart';

/// [data] als QR-Code (Fehlerkorrektur M) in SVG, mit Ruhezone. Kommt ohne
/// Bilder und Skripte aus und passt damit zur strengen Content-Security-
/// Policy der Weboberfläche.
String qrSvg(String data, {int size = 280}) {
  final image = QrImage(
      QrCode.fromData(data: data, errorCorrectLevel: QrErrorCorrectLevel.M));
  const quiet = 4;
  final n = image.moduleCount;
  final total = n + 2 * quiet;
  final path = StringBuffer();
  for (var row = 0; row < n; row++) {
    for (var col = 0; col < n; col++) {
      if (image.isDark(row, col)) {
        path.write('M${col + quiet} ${row + quiet}h1v1h-1z');
      }
    }
  }
  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 $total $total" '
      'width="$size" height="$size" shape-rendering="crispEdges" '
      'role="img" aria-label="QR-Code der Einladung">'
      '<rect width="$total" height="$total" fill="#fff"/>'
      '<path d="$path" fill="#000"/></svg>';
}
