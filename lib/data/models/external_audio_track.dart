/// 普通视频的外挂音轨，地址为本地路径或未注入应用凭据的 URL。
class ExternalAudioTrack {
  const ExternalAudioTrack({required this.name, required this.url});

  final String name;
  final String url;
}
