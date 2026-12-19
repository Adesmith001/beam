import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/pages/tabs/send_tab_vm.dart';
import 'package:localsend_isolates/model/device.dart';

void main() {
  test('group transfers follow identity across address changes', () {
    final first = Device.empty.copyWith(fingerprint: 'ABC', ip: '192.168.1.2', port: 53317);
    final moved = Device.empty.copyWith(fingerprint: 'abc', ip: '192.168.1.3', port: 53317);
    final other = Device.empty.copyWith(fingerprint: 'DEF', ip: '192.168.1.2', port: 53317);
    expect(sameSendRecipient(first, moved), isTrue);
    expect(sameSendRecipient(first, other), isFalse);
  });

  test('unidentified peers require a matching address and port', () {
    final first = Device.empty.copyWith(ip: '127.0.0.1', port: 1);
    final other = Device.empty.copyWith(ip: '127.0.0.1', port: 2);
    expect(sameSendRecipient(first, other), isFalse);
    expect(sameSendRecipient(Device.empty, Device.empty), isFalse);
    expect(sameSendRecipient(first, first.copyWith(fingerprint: 'ABC')), isFalse);
  });
}
