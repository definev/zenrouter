import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:zenrouter/src/coordinator/base.dart';
import 'package:zenrouter/src/coordinator/observer.dart';
import 'package:zenrouter/src/internal/type.dart';
import 'package:zenrouter/src/internal/reactive.dart';
import 'package:zenrouter/src/mixin/unique.dart';
import 'package:zenrouter/src/path/indexed.dart';
import 'package:zenrouter/src/path/navigation.dart';
import 'package:zenrouter/src/path/restoration.dart';
import 'package:zenrouter/src/path/transition.dart';
import 'package:zenrouter_core/zenrouter_core.dart';

/// A widget that renders a stack of pages based on a [NavigationPath].
///
/// This is the core widget for imperative navigation. It listens to the [path]
/// and updates the [Navigator] with the corresponding pages.
///
/// ## Role in Navigation Flow
///
/// [NavigationStack] is the visual representation of a [NavigationPath]:
/// 1. Listens to path changes via path listeners
/// 2. Uses Myers diff algorithm to calculate route changes
/// 3. Builds [Page] objects via the [resolver] callback
/// 4. Updates Flutter's Navigator with the page stack
///
/// The widget handles:
/// - Page creation and disposal
/// - Guard execution on pop attempts
/// - Route result completion
/// - State restoration
class NavigationStack<T extends RouteTarget> extends StatefulWidget {
  const NavigationStack({
    super.key,
    required this.path,
    required this.resolver,
    this.defaultRoute,
    this.observers = const [],
    this.coordinator,
    this.navigatorKey,
    this.parseRouteFromUri,
    this.restorationId,
    this.clipBehavior = Clip.hardEdge,
  }) : assert(
         restorationId == null ||
             (coordinator != null || parseRouteFromUri != null),
         'Please provide either coordinator or parseRouteFromUri for restoration working',
       );

  /// Creates a declarative navigation stack.
  ///
  /// This factory method creates a [DeclarativeNavigationStack] which manages
  /// the stack based on a list of routes.
  static DeclarativeNavigationStack<T> declarative<T extends RouteTarget>({
    required List<T> routes,
    required StackTransitionResolver<T> resolver,
    GlobalKey<NavigatorState>? navigatorKey,
    String? debugLabel,
    String? restorationId,
    T Function(Uri uri)? parseRouteFromUri,
    Clip clipBehavior = Clip.hardEdge,
  }) {
    return DeclarativeNavigationStack(
      routes: routes,
      navigatorKey: navigatorKey,
      debugLabel: debugLabel,
      resolver: resolver,
      restorationId: restorationId,
      parseRouteFromUri: parseRouteFromUri,
      clipBehavior: clipBehavior,
    );
  }

  /// Optional key for accessing the navigator state.
  final GlobalKey<NavigatorState>? navigatorKey;

  /// The associated coordinator
  final Coordinator? coordinator;

  final String? restorationId;

  final T Function(Uri uri)? parseRouteFromUri;

  /// A list of observers for this navigator.
  final List<NavigatorObserver> observers;

  /// The navigation path to render.
  final NavigationPath<T> path;

  /// Callback that converts routes to destinations.
  final StackTransitionResolver<T> resolver;

  /// Optional route to push when the stack initializes.
  final T? defaultRoute;

  /// Passed to [Navigator.clipBehavior].
  ///
  /// Defaults to [Clip.hardEdge], the default of [Navigator].
  final Clip clipBehavior;

  @override
  State<NavigationStack<T>> createState() => _NavigationStackState<T>();
}

class _NavigationStackState<T extends RouteTarget>
    extends State<NavigationStack<T>>
    with RestorationMixin {
  List<Page> _pages = [];
  List<T> _previousRoutes = [];

  List<NavigatorObserver> _observers = [];

  NavigationPathRestorable<T>? _restorable;
  late final HeroController _heroController;

  void _updateObservers() {
    _observers = switch (widget.coordinator) {
      CoordinatorNavigatorObserver coordinator => [
        ...coordinator.observers,
        ...widget.observers,
      ],
      _ => widget.observers,
    };
  }

  @override
  void initState() {
    super.initState();
    _heroController = MaterialApp.createMaterialHeroController();
    if (widget.defaultRoute != null) {
      widget.path.pushOrMoveToTop(widget.defaultRoute!);
    }
    widget.path.addListener(_updatePages);
    widget.path.addListener(_updateRestorable);
    _updatePages();
    _updateObservers();
  }

  @override
  void dispose() {
    widget.path.removeListener(_updatePages);
    widget.path.removeListener(_updateRestorable);
    _restorable?.dispose();
    _heroController.dispose();
    super.dispose();
  }

  Page _buildPage(T route) {
    /// Set path to route
    // ignore: invalid_use_of_protected_member
    route.bindStackPath(widget.path);
    final destination = widget.resolver(route);
    final RouteGuard? guard = switch (route) {
      final RouteGuard routeGuard => routeGuard,
      _ => destination.guard,
    };

    return destination.pageBuilder(
      context,
      ObjectKey(route),
      _buildPopScope(route: route, guard: guard, destination: destination),
    );
  }

  Widget _buildPopScope({
    required T route,
    required RouteGuard? guard,
    required StackTransition<T> destination,
  }) {
    Widget buildScope(bool canPop) {
      return PopScope(
        canPop: canPop,
        onPopInvokedWithResult: (didPop, result) async {
          // ignore: invalid_use_of_protected_member
          if (route.stackPath == null) route.bindStackPath(widget.path);
          if (!(kIsWeb || kIsWasm)) {
            assert(
              identical(route.stackPath, widget.path),
              'Route must be from the same path',
            );
          }

          switch (didPop) {
            case true when result != null:
              route.completeOnResult(result, widget.coordinator, true);
              route.onDidPop(result, widget.coordinator);
            case true:
              result = route.resultValue;
              route.completeOnResult(result, widget.coordinator, true);
              route.onDidPop(result, widget.coordinator);
            case false when route is RouteGuard:
              widget.path.pop();
            case false when destination.guard != null:
              final popped = switch (widget.coordinator) {
                null => await destination.guard?.popGuard(),
                // Never happen
                // coverage:ignore-start
                final coordinator => await destination.guard?.popGuardWith(
                  coordinator,
                ),
              };
              if (popped == true) widget.path.pop();
            case false:
            // coverage:ignore-end
          }
        },
        child: destination.builder(context),
      );
    }

    if (guard == null) return buildScope(true);

    final coordinator = widget.coordinator;
    final canPopListenable = switch (coordinator) {
      null => guard.canPopListenable,
      final c => guard.canPopListenableWith(c),
    };
    bool resolveCanPop() => switch (coordinator) {
      null => guard.canPop,
      final c => guard.canPopWith(c),
    };

    if (canPopListenable == null) return buildScope(resolveCanPop());

    return ListenableBuilder(
      listenable: canPopListenable.toFlutterListenable(),
      builder: (context, _) => buildScope(resolveCanPop()),
    );
  }

  void _updatePages() {
    final currentRoutes = widget.path.stack;

    // Calculate diff between previous and current routes
    final diffOps = myersDiff(
      _previousRoutes,
      currentRoutes,
      equals: identical,
    );

    // Build new pages list using diff operations
    final newPages = <Page>[];
    for (final op in diffOps) {
      switch (op) {
        case Keep<T>(:final oldIndex):
          // Reuse existing page
          newPages.add(_pages[oldIndex]);
        case Insert<T>(:final element):
          // Create new page
          newPages.add(_buildPage(element));
        case Delete<T>():
          // Skip deleted pages
          break;
      }
    }

    _pages = newPages;
    _previousRoutes = List.from(currentRoutes);
    setState(() {});
  }

  void _updateRestorable() {
    if (_restorable == null) return;
    if (listEquals(_restorable!.value, widget.path.stack)) return;
    _restorable!.value = widget.path.stack;
  }

  bool coordinatorEquals(Coordinator? a, Coordinator? b) {
    if (a is CoordinatorNavigatorObserver &&
        b is CoordinatorNavigatorObserver) {
      return listEquals(a.observers, b.observers);
    }
    return false;
  }

  @override
  void didUpdateWidget(covariant NavigationStack<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      oldWidget.path.removeListener(_updatePages);
      widget.path.addListener(_updatePages);
      // Reset previous routes and rebuild pages for the new path
      _previousRoutes = [];
      _updatePages();
    }
    if (!listEquals(oldWidget.observers, widget.observers) ||
        !coordinatorEquals(oldWidget.coordinator, widget.coordinator)) {
      _updateObservers();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_pages.isEmpty) return const SizedBox.shrink();
    // Each path Navigator must own a HeroController. Sibling stacks
    // (indexed shells, Drive creating another path) cannot share
    // MaterialApp's inherited controller.
    return HeroControllerScope(
      controller: _heroController,
      child: Navigator(
        key: widget.navigatorKey,
        pages: _pages,
        observers: _observers,
        clipBehavior: widget.clipBehavior,
        onDidRemovePage: (page) {},
        restorationScopeId: switch (widget.restorationId) {
          null => null,
          final restorationId => '${restorationId}_navigator',
        },
      ),
    );
  }

  @override
  String? get restorationId => switch (widget.restorationId) {
    null => null,
    final restorationId => '${restorationId}_stack',
  };

  @override
  void restoreState(RestorationBucket? oldBucket, bool initialRestore) {
    /// If the path is managed by Coordinator, it will be restored based on the Coordinator
    if (widget.coordinator != null) return;

    if (widget.parseRouteFromUri != null && _restorable == null) {
      _restorable ??= NavigationPathRestorable(widget.parseRouteFromUri!);
      registerForRestoration(_restorable!, '_path');
    }

    if (initialRestore && _restorable != null) {
      if (_restorable!.value.isNotEmpty == false) return;
      widget.path.restore(_restorable!.value);
    }
  }
}

/// A widget that manages a navigation stack declaratively.
///
/// Instead of pushing and popping, you provide a list of [routes]. The widget
/// calculates the difference between the old and new routes (using Myers diff)
/// and updates the stack accordingly.
///
/// ## Role in Navigation Flow
///
/// [DeclarativeNavigationStack] provides declarative navigation:
/// 1. Receives a list of routes as the source of truth
/// 2. Compares with previous route list using Myers diff
/// 3. Updates the underlying [NavigationPath] accordingly
/// 4. Uses the same [NavigationStack] for rendering
class DeclarativeNavigationStack<T extends RouteTarget> extends StatefulWidget {
  const DeclarativeNavigationStack({
    super.key,
    required this.routes,
    this.navigatorKey,
    this.debugLabel,
    required this.resolver,
    this.restorationId,
    this.parseRouteFromUri,
    this.clipBehavior = Clip.hardEdge,
  });

  /// The list of routes to display.
  final List<T> routes;

  /// Optional key for the navigator.
  final GlobalKey<NavigatorState>? navigatorKey;

  /// Optional debug label for the path.
  final String? debugLabel;

  /// Callback to resolve routes to pages.
  final StackTransitionResolver<T> resolver;

  final String? restorationId;

  /// Callback to parse routes from Uri.
  final T Function(Uri uri)? parseRouteFromUri;

  /// Passed to [Navigator.clipBehavior].
  final Clip clipBehavior;

  @override
  // ignore: library_private_types_in_public_api
  State<DeclarativeNavigationStack<T>> createState() =>
      _DeclarativeNavigationStackState<T>();
}

class _DeclarativeNavigationStackState<T extends RouteTarget>
    extends State<DeclarativeNavigationStack<T>> {
  late final path = NavigationPath<T>.create(label: widget.debugLabel);
  List<T> _previousRoutes = [];

  @override
  void initState() {
    super.initState();
    _updateStack();
  }

  @override
  void didUpdateWidget(DeclarativeNavigationStack<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.routes != oldWidget.routes) {
      _updateStack();
    }
  }

  void _updateStack() {
    // Calculate diff between previous and current routes
    final diffOps = myersDiff(_previousRoutes, widget.routes);

    // Apply the diff operations to the navigation path
    applyDiff(path, diffOps);

    // Update previous routes for next comparison
    _previousRoutes = List.from(widget.routes);
  }

  @override
  Widget build(BuildContext context) {
    return NavigationStack(
      path: path,
      resolver: widget.resolver,
      navigatorKey: widget.navigatorKey,
      restorationId: widget.restorationId,
      parseRouteFromUri: widget.parseRouteFromUri,
      clipBehavior: widget.clipBehavior,
    );
  }
}

/// Widget that builds an [IndexedStack] from an [IndexedStackPath].
/// Ensures that the stack caches pages when rebuilding the widget tree.
///
/// ## Role in Navigation Flow
///
/// [IndexedStackPathBuilder] renders indexed navigation:
/// 1. Receives an [IndexedStackPath] with fixed routes
/// 2. Builds all route widgets once and caches them
/// 3. Uses [IndexedStack] to show only the active route
/// 4. Rebuilds when the active index changes
class IndexedStackPathBuilder<T extends RouteUnique> extends StatefulWidget {
  const IndexedStackPathBuilder({
    super.key,
    required this.path,
    required this.coordinator,
    this.restorationId,
  });

  /// The path that maintains the indexed stack state.
  final IndexedStackPath<T> path;

  /// The coordinator used to resolve and build routes in the stack.
  final Coordinator coordinator;

  final String? restorationId;

  @override
  State<IndexedStackPathBuilder<T>> createState() =>
      _IndexedStackPathBuilderState<T>();
}

class _IndexedStackPathBuilderState<T extends RouteUnique>
    extends State<IndexedStackPathBuilder<T>> {
  List<Widget>? _children;

  List<Widget> _buildChildren(List<T> stack) =>
      stack.map((ele) => ele.build(widget.coordinator, context)).toList();

  @override
  Widget build(BuildContext context) {
    return IndexedStack(
      index: widget.path.activeIndex,
      children: _children ??= _buildChildren(widget.path.stack),
    );
  }
}
