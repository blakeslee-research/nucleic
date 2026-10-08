import {Config} from '@remotion/cli/config';

// Studio and CLI renders share the settings scripts/render-all.ts passes explicitly.
Config.setVideoImageFormat('jpeg');
Config.setJpegQuality(92);
Config.setCodec('h264');
Config.setCrf(18);
Config.setPixelFormat('yuv420p');
