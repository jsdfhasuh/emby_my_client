import 'package:flutter/foundation.dart';

import '../models/emby_models.dart';
import '../settings/library_sort_preferences.dart';
import 'library_content_profile.dart';

@immutable
class LibraryBrowseOrigin {
  const LibraryBrowseOrigin({
    required this.rootView,
    required this.profile,
    this.viewSession,
  });

  final EmbyItem rootView;
  final LibraryContentProfile profile;
  final LibraryViewSession? viewSession;

  bool get isValid => rootView.id.trim().isNotEmpty;
}

/// The chosen view and the current automatic layout for a library route stack.
class LibraryViewSession {
  LibraryViewSession(this.density);

  LibraryViewDensity density;
  LibraryViewDensity? automaticLayout;
  int revision = 0;

  void select(LibraryViewDensity density) {
    this.density = density;
    automaticLayout = null;
    revision++;
  }
}
