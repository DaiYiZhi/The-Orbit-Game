// The build prepends the pinned Emscripten loader and its base64 binary.
self.onmessage = async ({data}) => {
  try {
    const occt = await occtimportjs({wasmBinary: Uint8Array.from(atob(binary), c => c.charCodeAt(0))});
    const result = occt.ReadStepFile(data,{
      linearUnit:"meter", linearDeflectionType:"bounding_box_ratio",
      linearDeflection:.001, angularDeflection:.4,
    });
    if (!result.success || !result.meshes?.length) throw new Error("未读到 STEP 实体，请检查装配体是否包含全部零件。");
    if (result.meshes.length > 4096 || result.meshes.reduce((n,m) => n+m.index.array.length,0) > 3000000) {
      throw new Error("STEP 超过 4096 个实体或 100 万个三角形，请简化后重试。");
    }
    self.postMessage(result);
  } catch (error) {
    self.postMessage({error: error.message || "Open CASCADE 无法解析此 STEP。"});
  }
};
