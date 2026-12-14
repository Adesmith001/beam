import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the basket restores selection across container restarts', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    RefenaContainer createContainer() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );

    final first = createContainer();
    first.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: 'Beam'));
    final restored = createContainer();
    expect(restored.read(selectedSendingFilesProvider).single.bytes, 'Beam'.codeUnits);
  });
}
