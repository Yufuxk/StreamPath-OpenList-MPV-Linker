enum MpvOptionPicker { font, color, directory, file }

class MpvOptionGuide {
  const MpvOptionGuide(
    this.category,
    this.name,
    this.description,
    this.aliases, [
    this.picker,
  ]);
  final String category, name, description, aliases;
  final MpvOptionPicker? picker;
}

const mpvOptionGuides = <String, MpvOptionGuide>{
  'hwdec': MpvOptionGuide(
    '视频解码',
    '硬件解码',
    '选择可用的硬件解码方式，结果取决于显卡和视频输出。',
    '硬解 hw decode GPU',
  ),
  'vo': MpvOptionGuide('视频输出', '视频输出模块', '选择负责显示视频的输出模块。', 'renderer gpu-next'),
  'ao': MpvOptionGuide('音频', '音频输出模块', '选择负责播放声音的输出模块。', 'wasapi sound'),
  'fullscreen': MpvOptionGuide('窗口', '全屏播放', '设置新播放窗口是否全屏。', 'fs 全屏'),
  'volume': MpvOptionGuide(
    '音频',
    '初始音量',
    '设置播放器音量，播放恢复或其他设置可能覆盖此值。',
    '音量 loudness',
  ),
  'sub-font-size': MpvOptionGuide(
    '字幕',
    '字幕字号',
    '设置文字字幕字号，原有 ASS 样式可能仍优先。',
    '字幕大小 subtitle size',
  ),
  'sub-scale': MpvOptionGuide(
    '字幕',
    '字幕缩放',
    '缩放字幕文字，ASS 字幕的排版也可能受影响。',
    '字幕大小 subtitle size',
  ),
  'video-sync': MpvOptionGuide(
    '视频输出',
    '视频同步',
    '选择视频、音频与显示刷新之间的同步方式。',
    'vsync 掉帧',
  ),
  'deband': MpvOptionGuide('图像增强', '去色带', '减少渐变中的可见色带，依赖视频输出支持。', 'banding 渐变'),
  'sub-font': MpvOptionGuide(
    '字幕',
    '字幕字体',
    '选择文字字幕优先使用的字体家族。',
    'font 字体',
    MpvOptionPicker.font,
  ),
  'sub-pos': MpvOptionGuide('字幕', '字幕位置', '调整字幕的垂直位置。', 'position'),
  'sub-color': MpvOptionGuide(
    '字幕',
    '字幕颜色',
    '设置文字字幕的填充颜色。',
    '颜色 RGBA',
    MpvOptionPicker.color,
  ),
  'sub-border-color': MpvOptionGuide(
    '字幕',
    '字幕描边颜色',
    '设置文字字幕的描边颜色。',
    '颜色 RGBA',
    MpvOptionPicker.color,
  ),
  'aid': MpvOptionGuide('音频', '音轨选择', '按轨道编号或自动模式选择音轨。', 'audio track'),
  'sid': MpvOptionGuide('字幕', '字幕轨道选择', '按轨道编号或自动模式选择字幕。', 'subtitle track'),
  'alang': MpvOptionGuide('音频', '首选音轨语言', '按顺序设置自动选择音轨的语言偏好。', '音轨语言'),
  'slang': MpvOptionGuide('字幕', '首选字幕语言', '按顺序设置自动选择字幕的语言偏好。', '外挂字幕'),
  'video-zoom': MpvOptionGuide('缩放', '画面缩放', '改变画面在窗口中的缩放。', 'zoom'),
  'scale': MpvOptionGuide(
    '缩放',
    '放大算法',
    '选择支持的视频输出用于放大画面的滤镜。',
    'scaler lanczos',
  ),
  'tone-mapping': MpvOptionGuide(
    'HDR 与色彩',
    '色调映射',
    '选择把视频亮度范围映射到输出范围的算法。',
    'HDR 色彩',
  ),
  'interpolation': MpvOptionGuide(
    '图像增强',
    '帧插值',
    '在支持的显示同步模式下平滑视频呈现。',
    '插帧 smooth',
  ),
  'screenshot-dir': MpvOptionGuide(
    '截图',
    '截图目录',
    '指定截图文件的保存目录。',
    '截屏 capture',
    MpvOptionPicker.directory,
  ),
  'cache': MpvOptionGuide(
    '网络与缓存',
    '媒体缓存',
    '设置解复用读取是否使用缓存，可用模式由当前 MPV 提供。',
    'buffer 缓冲',
  ),
  'glsl-shaders': MpvOptionGuide(
    '脚本与着色器',
    '着色器引用',
    '按当前声明的顺序加载多个着色器。',
    'GLSL anime4k',
  ),
  'glsl-shader': MpvOptionGuide(
    '脚本与着色器',
    '单个着色器引用',
    '添加一个着色器文件引用，保留同一配置中的其他声明。',
    'GLSL shader',
    MpvOptionPicker.file,
  ),
};
