import 'package:flutter/material.dart';

import '../../models/upload_job.dart';
import '../../state/app_state.dart';

/// 恢复一个上传任务。
///
/// 如果任务是因为「仅 Wi-Fi」策略暂停的（message 以「等待」开头），弹窗让用户
/// 选择继续等 Wi-Fi，还是改用移动数据继续——否则用户点「继续」后马上又会被
/// 网络闸门停住，看起来就像“无法继续”。
Future<void> resumeUploadJob(
  BuildContext context,
  AppState state,
  UploadJob job,
) async {
  final waitingForNetwork = job.state == JobState.paused &&
      (job.message?.startsWith('等待') ?? false);

  if (!waitingForNetwork) {
    await state.resumeJob(job);
    return;
  }

  final useMetered = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('当前不是 Wi-Fi 网络'),
      content: Text(
        '${job.message ?? '任务正在等待 Wi-Fi'}。\n\n'
        '现在改用移动数据继续上传吗？本次任务会一直使用移动数据，直到结束。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('继续等 Wi-Fi'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('改用移动数据'),
        ),
      ],
    ),
  );

  if (useMetered == null) return;
  await state.resumeJob(job, allowMetered: useMetered);
}
