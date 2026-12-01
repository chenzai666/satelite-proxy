import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/backend.dart';

void main() {
  test('Windows paths display in the form Explorer uses', () {
    expect(displayWindowsPath(r'\\?\E:\下载\应用\sing-box.exe'), r'E:\下载\应用\sing-box.exe');
    expect(displayWindowsPath(r'\\?\UNC\host\share\应用'), r'\\host\share\应用');
    expect(displayWindowsPath(r'E:\下载\应用'), r'E:\下载\应用');
    expect(displayWindowsPath(r'\\?\Volume{example}\app'), r'\\?\Volume{example}\app');
  });
}
