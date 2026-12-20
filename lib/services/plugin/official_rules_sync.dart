import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/bean/widget/source_quality_badge.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';

/// Installs every rule from the official catalog that this device hasn't been
/// given before, then updates outdated ones if startup updates are enabled.
///
/// Names already handed out are remembered, so a rule the user deletes stays
/// deleted; only rules newly added to the catalog get installed later.
///
/// The first sync on a device puts [firstInstallOrder] on top and the rest by
/// measured quality, so the 播放来源 sheet lists the best sources first. Later
/// syncs keep the user's order.
Future<({int installed, int updated})> syncOfficialRules(
  PluginsController controller, {
  required bool updateExisting,
}) async {
  final catalog = await controller.refreshPluginCatalog();
  final known = _knownRuleKeys();
  final present = {
    for (final plugin in controller.pluginList) pluginNameKey(plugin.name),
  };

  final offered = [
    for (final item in catalog) item.name,
    ...keptDeprecatedRules,
  ];
  var installed = 0;
  for (final name in offered) {
    final key = pluginNameKey(name);
    if (present.contains(key) || known.contains(key)) continue;
    final result = await controller.tryUpdatePluginByName(name);
    if (result == PluginUpdateResult.updated) {
      installed++;
      present.add(key);
    }
  }

  if (known.isEmpty && installed > 0) {
    await _applyOrder(
      controller,
      sortForFirstInstall(controller.pluginList.toList(), (p) => p.name),
    );
  }

  // Failed installs stay unknown so the next launch retries them.
  final offeredKeys = {for (final name in offered) pluginNameKey(name)};
  await GStorage.putSetting<String>(
    SettingsKeys.officialRulesKnown,
    {...known, ...offeredKeys.intersection(present)}.join('\n'),
  );

  var updated = 0;
  if (updateExisting) {
    final batch = await controller.tryUpdateAllPlugin(ensureCatalog: false);
    updated = batch.updated;
  }
  return (installed: installed, updated: updated);
}

Future<void> syncOfficialRulesWithFeedback(
  PluginsController controller, {
  required bool updateExisting,
}) async {
  try {
    final result = await syncOfficialRules(
      controller,
      updateExisting: updateExisting,
    );
    final parts = [
      if (result.installed > 0) '已自动添加 ${result.installed} 条官方规则',
      if (result.updated > 0) '已更新 ${result.updated} 条规则',
    ];
    if (parts.isNotEmpty) {
      KazumiDialog.showToast(message: parts.join('，'));
    }
  } catch (error, stackTrace) {
    KazumiLogger().w(
      'Plugin: official rule sync failed',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// Marked deprecated upstream but still working. The catalog index skips
/// deprecated rules, so these are fetched from the repository by name. They
/// get no updates, since updates follow the catalog.
const keptDeprecatedRules = ['xfdmnext'];

/// Hand-picked: the measured numbers tie on most of these sources, so their
/// order is a judgement call rather than something the badge data decides.
const firstInstallOrder = [
  'xfdmnext',
  'xfdmneo',
  '欧乐影院',
  'moonci',
  'aafun',
  'dmghg1',
  '7sefun',
  'dm84',
  'milimili',
  'sorani',
  'mxdm',
];

/// [firstInstallOrder] first, then everything else by measured quality.
List<T> sortForFirstInstall<T>(List<T> items, String Function(T) nameOf) {
  int rank(T item) {
    final index = firstInstallOrder.indexOf(pluginNameKey(nameOf(item)));
    return index < 0 ? firstInstallOrder.length : index;
  }

  final byQuality = sortByQuality(items, nameOf).indexed.toList()
    ..sort((a, b) {
      final c = rank(a.$2).compareTo(rank(b.$2));
      return c != 0 ? c : a.$1.compareTo(b.$1);
    });
  return [for (final (_, item) in byQuality) item];
}

// One rule at a time through onReorder: plugins_controller.dart stays as
// upstream has it.
Future<void> _applyOrder(
  PluginsController controller,
  List<Plugin> target,
) async {
  for (var i = 0; i < target.length; i++) {
    final from = controller.pluginList.indexWhere(
      (p) => p.name == target[i].name,
    );
    if (from > i) await controller.onReorder(from, i);
  }
}

Set<String> _knownRuleKeys() {
  final raw = GStorage.getSetting(SettingsKeys.officialRulesKnown);
  return raw.split('\n').where((name) => name.isNotEmpty).toSet();
}
