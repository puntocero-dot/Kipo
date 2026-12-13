// Elegir un archivo (imagen o PDF) para un documento KYC.
// Web: <input type="file"> temporal (permite PDF). Nativo: galería de imágenes.
import * as ImagePicker from 'expo-image-picker';
import { Platform } from 'react-native';
import type { PickedFile } from '../api/documents';

function pickWeb(): Promise<PickedFile | null> {
  return new Promise((resolve) => {
    const input = document.createElement('input');
    input.type = 'file';
    input.accept = 'image/jpeg,image/png,image/webp,application/pdf';
    input.style.display = 'none';
    input.onchange = () => {
      const f = input.files?.[0];
      input.remove();
      resolve(f ? { blob: f, mime: f.type, size: f.size } : null);
    };
    input.oncancel = () => {
      input.remove();
      resolve(null);
    };
    document.body.appendChild(input);
    input.click();
  });
}

export async function pickKycFile(): Promise<PickedFile | null> {
  if (Platform.OS === 'web') return pickWeb();
  const perm = await ImagePicker.requestMediaLibraryPermissionsAsync();
  if (!perm.granted) return null;
  const res = await ImagePicker.launchImageLibraryAsync({ mediaTypes: ImagePicker.MediaTypeOptions.Images, quality: 0.7 });
  if (res.canceled || !res.assets?.[0]) return null;
  const asset = res.assets[0];
  const blob = await (await fetch(asset.uri)).blob();
  return { blob, mime: asset.mimeType ?? blob.type ?? 'image/jpeg', size: blob.size };
}
