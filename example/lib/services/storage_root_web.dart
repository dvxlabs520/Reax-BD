/// A browser has no folders: a database is known by its name alone.
Future<String> documentsPath() async => '';

/// The name is all there is to a root.
Future<String> createRoot(String documents, String name) async => name;
