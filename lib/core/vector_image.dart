import 'dart:convert';
import 'dart:typed_data';

import 'package:xml/xml.dart';

String? sanitizeSvg(Uint8List bytes) {
  if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) return null;
  final text = utf8.decode(bytes, allowMalformed: true).trim();
  if (!(text.startsWith('<svg') || text.startsWith('<?xml')) ||
      RegExp(r'<!DOCTYPE|<!ENTITY', caseSensitive: false).hasMatch(text)) {
    return null;
  }
  try {
    final document = XmlDocument.parse(text);
    final root = document.rootElement;
    if (root.name.local != 'svg') return null;
    final forbidden = {
      'script',
      'foreignobject',
      'image',
      'iframe',
      'object',
      'link',
      'animate',
      'set',
    };
    for (final node in document.descendants.whereType<XmlElement>()) {
      if (forbidden.contains(node.name.local.toLowerCase())) return null;
      for (final attribute in node.attributes) {
        final name = attribute.name.local.toLowerCase();
        final value = attribute.value.trim();
        if (RegExp(r'^on[a-z]').hasMatch(name) ||
            (name == 'href' && !value.startsWith('#')))
          return null;
        if (_externalStyle(value)) return null;
      }
      if (node.name.local == 'style' && _externalStyle(node.innerText))
        return null;
    }
    return root.toXmlString();
  } on XmlException {
    return null;
  }
}

bool _externalStyle(String value) {
  final normalized = value.toLowerCase();
  if (normalized.contains('@import') || normalized.contains('javascript:'))
    return true;
  return RegExp(
    r'url\s*\(([^)]*)\)',
    caseSensitive: false,
  ).allMatches(value).any((match) {
    final target = match
        .group(1)!
        .trim()
        .replaceAll(RegExp('[\"\']'), '')
        .trim();
    return !target.startsWith('#');
  });
}
