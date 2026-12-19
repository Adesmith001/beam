import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/config/init.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/tabs/files_tab.dart';
import 'package:localsend_app/pages/tabs/receive_tab.dart';
import 'package:localsend_app/pages/tabs/send_tab.dart';
import 'package:localsend_app/pages/tabs/settings_tab.dart';
import 'package:localsend_app/pages/tabs/transfers_tab.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/provider/tv_provider.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/widget/beam_glass_panel.dart';
import 'package:localsend_app/widget/beam_logo.dart';
import 'package:localsend_app/widget/responsive_builder.dart';
import 'package:localsend_app/widget/tv_focus_ring.dart';
import 'package:localsend_app/widget/tv_side_menu_focus.dart';
import 'package:refena_flutter/refena_flutter.dart';

enum HomeTab {
  files(Icons.folder_outlined),
  receive(Icons.wifi),
  send(Icons.send),
  settings(Icons.settings),
  transfers(Icons.swap_vert)
  ;

  const HomeTab(this.icon);

  final IconData icon;

  static const beamDestinations = [files, send, transfers, settings];
  static const desktopDestinations = [files, receive, send, settings];

  HomeTab get beamDestination => this == receive ? send : this;

  String get label {
    switch (this) {
      case HomeTab.files:
        return t.general.files;
      case HomeTab.receive:
        return t.receiveTab.title;
      case HomeTab.send:
        return t.sendTab.title;
      case HomeTab.settings:
        return t.settingsTab.title;
      case HomeTab.transfers:
        return t.beam.transfers;
    }
  }
}

class HomePage extends StatefulWidget {
  final HomeTab initialTab;

  /// It is important for the initializing step
  /// because the first init clears the cache
  final bool appStart;

  const HomePage({
    required this.initialTab,
    required this.appStart,
    super.key,
  });

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with Refena {
  bool _dragAndDropIndicator = false;

  @override
  void initState() {
    super.initState();

    ensureRef((ref) async {
      ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(widget.initialTab));
      await postInit(context, ref, widget.appStart);
    });
  }

  @override
  Widget build(BuildContext context) {
    Translations.of(context); // rebuild on locale change
    final vm = context.watch(homePageControllerProvider);
    final isBeamMobile = checkPlatformCanReceiveShareIntent() && !context.watch(tvProvider);
    final destinations = isBeamMobile ? HomeTab.beamDestinations : HomeTab.desktopDestinations;
    final selected = destinations.indexOf(isBeamMobile ? vm.currentTab.beamDestination : vm.currentTab);
    String destinationLabel(HomeTab tab) => isBeamMobile && tab == HomeTab.send ? t.beam.nearby : tab.label;

    return DropTarget(
      onDragEntered: (_) {
        setState(() {
          _dragAndDropIndicator = true;
        });
      },
      onDragExited: (_) {
        setState(() {
          _dragAndDropIndicator = false;
        });
      },
      onDragDone: (event) async {
        var skippedLinks = false;
        var skippedEmptyFolders = false;
        var invalidFolder = false;
        // the drop may contain a mix of files and directories
        final droppedDirectories = event.files.where((file) => Directory(file.path).existsSync()).toList();
        final droppedFiles = event.files.where((file) => !Directory(file.path).existsSync()).toList();

        for (final directory in droppedDirectories) {
          try {
            await ref
                .redux(selectedSendingFilesProvider)
                .dispatchAsync(
                  AddDirectoryAction(directory.path, onSkippedLink: (_) => skippedLinks = true, onEmptyFolder: (_) => skippedEmptyFolders = true),
                );
          } on FormatException {
            invalidFolder = true;
          }
        }

        if (droppedFiles.isNotEmpty) {
          await ref
              .redux(selectedSendingFilesProvider)
              .dispatchAsync(
                AddFilesAction(
                  files: droppedFiles,
                  converter: CrossFileConverters.convertXFile,
                ),
              );
        }
        vm.changeTab(HomeTab.send);
        if ((skippedLinks || skippedEmptyFolders || invalidFolder) && context.mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(
              content: Text(
                [
                  if (skippedLinks) t.beam.folderLinksSkipped,
                  if (skippedEmptyFolders) t.beam.emptyFoldersSkipped,
                  if (invalidFolder) t.beam.folderSelectionFailed,
                ].join('\n'),
              ),
            ),
          );
        }
      },
      child: ResponsiveBuilder(
        builder: (sizingInformation) {
          return Scaffold(
            body: TvSideMenuFocus(
              selectedIndex: selected,
              menu: sizingInformation.isMobile
                  ? null
                  : NavigationRail(
                      selectedIndex: selected,
                      onDestinationSelected: (index) => vm.changeTab(destinations[index]),
                      extended: sizingInformation.isDesktop,
                      backgroundColor: beamNavy,
                      indicatorColor: beamBlue.withValues(alpha: 0.35),
                      selectedIconTheme: const IconThemeData(color: beamCyan),
                      unselectedIconTheme: const IconThemeData(color: Colors.white70),
                      selectedLabelTextStyle: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
                      unselectedLabelTextStyle: const TextStyle(color: Colors.white70),
                      leading: sizingInformation.isDesktop
                          ? Column(
                              children: [
                                const SizedBox(height: 12),
                                const BeamLogo(withText: true, size: 76, textColor: Colors.white),
                                const SizedBox(height: 8),
                              ],
                            )
                          : const Padding(
                              padding: EdgeInsets.only(top: 12, bottom: 8),
                              child: BeamLogo(withText: false, size: 64),
                            ),
                      destinations: destinations.map((tab) {
                        return NavigationRailDestination(
                          // The initial tab, not the current one: the tab is only set after the first frame.
                          icon: _RailIcon(icon: tab.icon, autofocus: tab == widget.initialTab),
                          label: Text(destinationLabel(tab)),
                        );
                      }).toList(),
                    ),
              page: SafeArea(
                left: sizingInformation.isMobile,
                child: Stack(
                  children: [
                    PageView(
                      controller: vm.controller,
                      physics: const NeverScrollableScrollPhysics(),
                      children: [
                        FilesTab(onChooseDevice: () => vm.changeTab(HomeTab.send)),
                        if (isBeamMobile) ...[
                          _NearbyPane(tab: HomeTab.receive, onChangeTab: vm.changeTab, child: const ReceiveTab()),
                          _NearbyPane(tab: HomeTab.send, onChangeTab: vm.changeTab, child: const SendTab()),
                        ] else ...[
                          const ReceiveTab(),
                          const SendTab(),
                        ],
                        const SettingsTab(),
                        if (isBeamMobile) const TransfersTab(),
                      ],
                    ),
                    if (_dragAndDropIndicator)
                      Container(
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: Theme.of(context).scaffoldBackgroundColor,
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.file_download, size: 128),
                            const SizedBox(height: 30),
                            Text(t.sendTab.placeItems, style: Theme.of(context).textTheme.titleLarge),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
            bottomNavigationBar: sizingInformation.isMobile
                ? NavigationBar(
                    selectedIndex: selected,
                    onDestinationSelected: (index) => vm.changeTab(destinations[index]),
                    destinations: destinations.map((tab) {
                      return NavigationDestination(icon: Icon(tab.icon), label: destinationLabel(tab));
                    }).toList(),
                  )
                : null,
          );
        },
      ),
    );
  }
}

class _NearbyPane extends StatelessWidget {
  final HomeTab tab;
  final ValueChanged<HomeTab> onChangeTab;
  final Widget child;

  const _NearbyPane({required this.tab, required this.onChangeTab, required this.child});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: BeamGlassPanel(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: SegmentedButton<HomeTab>(
                segments: [
                  ButtonSegment(value: HomeTab.send, label: Text(t.sendTab.title)),
                  ButtonSegment(value: HomeTab.receive, label: Text(t.receiveTab.title)),
                ],
                selected: {tab},
                onSelectionChanged: (selection) => onChangeTab(selection.single),
              ),
            ),
          ),
        ),
        Expanded(child: child),
      ],
    );
  }
}

/// [NavigationRail] has no focus style, so on TV the icon draws the ring around the indicator it is centered in.
class _RailIcon extends StatefulWidget {
  final IconData icon;

  /// On TV, focuses this item when the page opens with nothing focused, so that the first key press starts from the menu.
  /// Otherwise the first Down goes to the topmost control, such as the History button of the Receive tab.
  final bool autofocus;

  const _RailIcon({required this.icon, required this.autofocus});

  @override
  State<_RailIcon> createState() => _RailIconState();
}

class _RailIconState extends State<_RailIcon> {
  bool _didAutofocus = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.autofocus && !_didAutofocus && context.ref.read(tvProvider)) {
      _didAutofocus = true;
      // The destination's ink well owns the focus node; like Focus.autofocus, this only applies if nothing else has focus.
      FocusScope.of(context).autofocus(Focus.of(context));
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      // The size of the Material 3 rail indicator, which is laid out the same size around the icon anyway.
      width: 56,
      height: 32,
      child: TvFocusRing(
        shape: const StadiumBorder(),
        child: Center(child: Icon(widget.icon)),
      ),
    );
  }
}
