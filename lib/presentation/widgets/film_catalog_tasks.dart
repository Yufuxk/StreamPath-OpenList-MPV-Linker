import 'package:flutter/material.dart';

import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../theme/app_theme.dart';
import 'film_fast_task_ui.dart';
import 'settings_group_card.dart';
import 'sp_controls.dart';
import 'sp_icons.dart';

class FilmCatalogTasks extends StatelessWidget {
  const FilmCatalogTasks({super.key, required this.catalog});
  final FilmCatalogController catalog;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([catalog.taskChanges, catalog.fastTaskState]),
    builder: (context, _) => _buildPanel(context),
  );

  Widget _buildPanel(BuildContext context) {
    final c = catalog;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fast = c.fastTaskState.value;
    final fastPaused = fast != null && !fast.active;
    final fastError = c.fastTaskNotice ?? fast?.error;
    final messages = {?c.scanError, ?c.scrapeError, ?fastError};
    if (fast == null && !c.fullSpeedActive) messages.remove('fastTaskPending');
    final l10n = context.l10n;
    final statusStyle = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    return SettingsProgressPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Row(
            children: [
              Icon(
                SPIcons.diagnostic,
                color: AppTheme.accentForeground(scheme),
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AppText('影视库任务进度', style: theme.textTheme.titleSmall),
              ),
            ],
          ),
          if (!c.busy &&
              !c.scraping &&
              !c.scrapeCancelling &&
              !fastPaused &&
              messages.isEmpty)
            AppText('空闲', style: statusStyle),
          if (c.busy) ...[
            const LinearProgressIndicator(),
            Text(
              c.progress == null
                  ? l10n.text('正在扫描…')
                  : l10n.format('扫描：已读取 {dirs} 个目录 · 发现 {files} 个文件 · {path}', {
                      'dirs': c.progress!.directories,
                      'files': c.progress!.files,
                      'path': c.progress!.path,
                    }),
              style: statusStyle,
            ),
            SPButton(
              onPressed: c.cancelling ? null : c.cancel,
              label: AppText(c.cancelling ? '正在取消…' : '取消扫描'),
            ),
          ],
          if (c.scraping || c.scrapeCancelling) ...[
            if (!c.scrapePaused && !c.scrapeCancelling)
              const LinearProgressIndicator(),
            AppText(
              c.scrapeCancelling
                  ? '正在取消…'
                  : c.scrapePaused
                  ? '刮削已暂停'
                  : c.tmdb.retryUntil.value != null
                  ? '等待重试'
                  : '正在刮削…',
              style: statusStyle,
            ),
            Text(
              l10n.format('已处理 {processed}/{total} 个文件 · 已匹配 {matched} 个', {
                'processed': c.scrapeProcessed,
                'total': c.scrapeTotal,
                'matched': c.scrapedCount,
              }),
              style: statusStyle,
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                SPButton(
                  onPressed: c.scrapeCancelling ? null : c.toggleScraping,
                  label: AppText(c.scrapePaused ? '继续刮削' : '暂停刮削'),
                ),
                SPButton(
                  onPressed: c.scrapeCancelling ? null : c.cancelScraping,
                  label: const AppText('取消刮削'),
                ),
              ],
            ),
          ],
          if (fastPaused) ...[
            AppText(
              c.fastTaskCancelling ? '正在取消…' : '全速任务已暂停',
              style: statusStyle,
            ),
            Text(
              l10n.format('刮削：已处理 {done} / 已发现 {total} · 已匹配 {matched}', {
                'done': fast.processed,
                'total': fast.total,
                'matched': fast.matched,
              }),
              style: statusStyle,
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                SPButton(
                  onPressed: c.fastTaskCancelling
                      ? null
                      : () => runFilmFastTask(
                          context,
                          c,
                          c.resumeFastTask,
                          recovery: true,
                        ),
                  label: const AppText('恢复'),
                ),
                SPButton(
                  onPressed: c.fastTaskCancelling ? null : c.cancelFastTask,
                  label: const AppText('放弃任务'),
                ),
              ],
            ),
          ],
          for (final message in messages)
            AppText(
              filmCatalogErrorText(message),
              style:
                  message == 'cancelled' ||
                      message == 'scrapeCancelled' ||
                      message == 'fastTaskCancelled'
                  ? statusStyle
                  : statusStyle?.copyWith(color: scheme.error),
            ),
        ],
      ),
    );
  }
}
