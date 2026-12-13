program FireFX_RenderTests;

// Copyright (c) 2026 VRAMの魔術師
// SPDX-License-Identifier: GPL-3.0-only
// 本番AUF2をロードし、AviUtl2のコールバック境界とD3D11の描画を検査する。

{$APPTYPE CONSOLE}
{$POINTERMATH ON}

uses
  Winapi.Windows, Winapi.D3D11, Winapi.D3DCommon, Winapi.D3DCompiler, Winapi.DXGI,
  Winapi.DXGIFormat, System.SysUtils, System.Types, System.Math, System.Generics.Collections,
  System.Diagnostics, Vcl.Graphics, Vcl.Imaging.pngimage,
  AviUtl2FilterTypes in '..\Source\Lib\AviUtl2FilterTypes.pas',
  FireFX_Field in '..\Source\Common\FireFX_Field.pas',
  FireFX_Settings in '..\Source\Common\FireFX_Settings.pas';

type
  TRequiredVersion = function: Cardinal; cdecl;
  TInitialize = function(Version: Cardinal): Byte; cdecl;
  TUninitialize = procedure; cdecl;
  TGetTable = function: PFILTER_PLUGIN_TABLE; cdecl;
  PSelectOption = ^TFILTER_ITEM_SELECT_ITEM;
  TImageStats = record
    Alpha, Blue, Red: Int64;
    X: Double;
  end;

const
  W = 720;
  H = 520;
  VertexSource: AnsiString = 'float4 main(uint id:SV_VertexID):SV_Position {'+
    'float2 p=float2((id<<1)&2,id&2); return float4(p*float2(2,-2)+float2(-1,1),0,1); }';

var
  Table: PFILTER_PLUGIN_TABLE;
  Items: TDictionary<string, Pointer>;
  Scene: TSCENE_INFO;
  Obj: TOBJECT_INFO;
  Video: TFILTER_PROC_VIDEO;
  Edit: TEDIT_SECTION;
  ImageParam: TOBJECT_IMAGE_PARAM;
  Output: TFirePixels;
  SavedValue: UTF8String;
  Preset: PFILTER_ITEM_SELECT;
  Button: PFILTER_ITEM_BUTTON;
  ApplyTarget, FailureItem, OutputPath: string;
  PresetPowerWrites: Integer;
  CopyCalls, GPUCalls, CPUCalls, ShaderFieldCount, TimelineMode: Integer;
  ImageWidth, ImageHeight, ImageLeft, ImageTop: Integer;
  FailShader: Boolean;
  Device: ID3D11Device;
  Context: ID3D11DeviceContext;
  VertexShader: ID3D11VertexShader;
  PixelShader: ID3D11PixelShader;
  DriverLabel: string;

procedure Check(Condition: Boolean; const Message: string);
begin
  if not Condition then raise Exception.Create(Message);
end;

procedure CheckHR(Value: HRESULT; const Message: string);
begin
  Check(Succeeded(Value), Message+' (0x'+IntToHex(Cardinal(Value), 8)+')');
end;

procedure CheckShaderResource(Module: HMODULE);
var
  Info: HRSRC;
  Resource: Pointer;
  Code, Errors: ID3DBlob;
begin
  Info := FindResource(Module, PWideChar(101), RT_RCDATA);
  Check(Info <> 0, 'embedded HLSL resource');
  Resource := LockResource(LoadResource(Module, Info));
  Check(Resource <> nil, 'embedded HLSL bytes');
  if Failed(D3DCompile(Resource, SizeofResource(Module, Info), nil, nil,
    nil, 'psmain', 'ps_5_0', 0, 0, Code, Errors)) then
  begin
    if Errors <> nil then Writeln(string(AnsiString(PAnsiChar(Errors.GetBufferPointer))));
    raise Exception.Create('embedded shader did not compile');
  end;
end;

function ItemKind(Item: Pointer): string;
begin
  Result := PPWideChar(Item)^;
end;

function ChoiceItem(Selector: PFILTER_ITEM_SELECT; I: Integer): PSelectOption;
begin
  Result := PSelectOption(Selector.List);
  Inc(Result, I);
end;

function ItemNamed(const Name: string): Pointer;
begin
  Result := Items[Name];
end;

procedure SetTrack(Track: TFireTrack; Value: Double);
begin
  PFILTER_ITEM_TRACK(ItemNamed(FIRE_TRACKS[Track].Name)).Value := Value;
end;

function GetValue(Handle: OBJECT_HANDLE; Effect, Item: LPCWSTR): PAnsiChar; cdecl;
var
  P: Pointer;
  Kind: string;
  Color: PFILTER_ITEM_COLOR;
begin
  Result := nil;
  if not Items.TryGetValue(Item, P) then Exit;
  Kind := ItemKind(P);
  if Kind = 'track' then
    SavedValue := UTF8String(FloatToStr(PFILTER_ITEM_TRACK(P).Value, TFormatSettings.Invariant))
  else if Kind = 'select' then
    SavedValue := UTF8String(string(ChoiceItem(P, PFILTER_ITEM_SELECT(P).Value).Name))
  else if Kind = 'check' then
    SavedValue := UTF8String(IntToStr(PFILTER_ITEM_CHECK(P).Value))
  else if Kind = 'color' then
  begin
    Color := P;
    SavedValue := UTF8String(IntToHex(Color.R, 2)+IntToHex(Color.G, 2)+IntToHex(Color.B, 2));
  end
  else Exit;
  Result := PAnsiChar(SavedValue);
end;

function SetValue(Handle: OBJECT_HANDLE; Effect, Item: LPCWSTR; Value: PAnsiChar): Boolean; cdecl;
var
  P: Pointer;
  Kind, ValueText: string;
  I, Color: Integer;
begin
  Result := False;
  if string(Item) = FIRE_TRACKS[ftPower].Name then Inc(PresetPowerWrites);
  if (string(Effect) <> ApplyTarget) or (string(Item) = FailureItem) or
    not Items.TryGetValue(Item, P) then Exit;
  Kind := ItemKind(P);
  ValueText := string(UTF8String(Value));
  if Kind = 'track' then
    PFILTER_ITEM_TRACK(P).Value := StrToFloat(ValueText, TFormatSettings.Invariant)
  else if Kind = 'select' then
  begin
    I := 0;
    while ChoiceItem(P, I).Name <> nil do
    begin
      if ValueText = string(ChoiceItem(P, I).Name) then
      begin
        PFILTER_ITEM_SELECT(P).Value := ChoiceItem(P, I).Value;
        Exit(True);
      end;
      Inc(I);
    end;
    Exit;
  end
  else if Kind = 'check' then
    PFILTER_ITEM_CHECK(P).Value := StrToInt(ValueText)
  else if Kind = 'color' then
  begin
    Color := StrToInt('$'+ValueText);
    PFILTER_ITEM_COLOR(P).R := Byte(Color shr 16);
    PFILTER_ITEM_COLOR(P).G := Byte(Color shr 8 and 255);
    PFILTER_ITEM_COLOR(P).B := Byte(Color and 255);
  end
  else Exit;
  Result := True;
end;

procedure Apply(Index: Integer);
var
  Power: PFILTER_ITEM_TRACK;
  SavedPower: Double;
begin
  Power := ItemNamed(FIRE_TRACKS[ftPower].Name);
  SavedPower := Power.Value;
  PresetPowerWrites := 0;
  Preset.Value := Index;
  Button.Callback2(@Edit, @Obj, PWideChar(ApplyTarget), Button.Name);
  Check((PresetPowerWrites = 0) and (Power.Value = SavedPower),
    'preset and rollback leave the fire power track untouched');
end;

function FindObject(Layer, Frame: Integer): OBJECT_HANDLE; cdecl;
begin
  Result := nil;
  if (Layer = Obj.Layer) and (Frame >= Obj.FrameS) and (Frame <= Obj.FrameE) then Result := @Obj;
end;

function ReadPower(Handle: OBJECT_HANDLE; Effect, Item: LPCWSTR; Frame: Double;
  Value: PDouble): Boolean; cdecl;
begin
  Result := (Handle = @Obj) and (string(Effect) = FIRE_EFFECT_NAME) and (string(Item) = '火力');
  if not Result then Exit;
  Frame := Frame-Obj.FrameS;
  case TimelineMode of
    1: Value^ := EnsureRange((Frame-30)*(-100/30), 0, 100);
    2: Value^ := EnsureRange(0.75-Frame*0.04, 0, 150);
    3: Result := False;
  else
    Value^ := PFILTER_ITEM_TRACK(ItemNamed('火力')).Value;
  end;
end;

procedure SetImage(Buffer: PPIXEL_RGBA; Width, Height: Integer); cdecl;
begin
  Check((Width > 0) and (Height > 0) and (Width <= FIRE_MAX_SIDE) and (Height <= FIRE_MAX_SIDE)
    and (Int64(Width)*Height <= FIRE_MAX_PIXELS), 'valid output dimensions');
  ImageWidth := Width;
  ImageHeight := Height;
  if Buffer <> nil then
  begin
    Inc(CPUCalls);
    SetLength(Output, Width*Height);
    Move(Buffer^, Output[0], Width*Height*SizeOf(TPIXEL_RGBA));
  end;
end;

function OutputTransform(Handle: OBJECT_HANDLE; Offset: Double; P: POBJECT_IMAGE_PARAM;
  ParamSize: Integer): Boolean; cdecl;
begin
  Result := ParamSize = SizeOf(P^);
  if Result then
  begin
    P^ := Default(TOBJECT_IMAGE_PARAM);
    P^.SX := 1;
    P^.SY := 1;
    P^.SZ := 1;
    P^.Alpha := 1;
  end;
end;

function CopyBackground(Dest, Src: LPCWSTR): Boolean; cdecl;
begin
  Inc(CopyCalls);
  Result := (string(Src) = 'framebuffer') and (string(Dest) = 'resource:SYNC_FireFX.Background');
end;

function BackgroundSize(Name: LPCWSTR; Width, Height: PInteger): Boolean; cdecl;
begin
  Width^ := Scene.Width;
  Height^ := Scene.Height;
  Result := True;
end;

procedure StartGPU;
var
  Level: D3D_FEATURE_LEVEL;
  VsCode, Errors: ID3DBlob;
begin
  DriverLabel := 'hardware';
  if Failed(D3D11CreateDevice(nil, D3D_DRIVER_TYPE_HARDWARE, 0, 0,
    nil, 0, D3D11_SDK_VERSION, Device, Level, Context)) then
  begin
    DriverLabel := 'WARP';
    CheckHR(D3D11CreateDevice(nil, D3D_DRIVER_TYPE_WARP, 0, 0,
      nil, 0, D3D11_SDK_VERSION, Device, Level, Context), 'D3D11 device');
  end;
  CheckHR(D3DCompile(PAnsiChar(VertexSource), Length(VertexSource), nil, nil,
    nil, 'main', 'vs_5_0', 0, 0, VsCode, Errors), 'vertex shader compile');
  CheckHR(Device.CreateVertexShader(VsCode.GetBufferPointer, VsCode.GetBufferSize,
    nil, @VertexShader), 'vertex shader create');
end;

function ExecShader(Code: PByte; CodeSize: Integer; Target: LPCWSTR; Resources: PPWideChar;
  ResourceCount: Integer; Constants: Pointer; ConstantSize: Integer;
  BlendState, SamplerState: Pointer): Boolean; cdecl;
var
  TargetTexture, Staging, Background: ID3D11Texture2D;
  TargetView: ID3D11RenderTargetView;
  BackgroundView: ID3D11ShaderResourceView;
  Buffer: ID3D11Buffer;
  Desc: D3D11_TEXTURE2D_DESC;
  BufferDesc: D3D11_BUFFER_DESC;
  Data: D3D11_SUBRESOURCE_DATA;
  Viewport: D3D11_VIEWPORT;
  Mapped: D3D11_MAPPED_SUBRESOURCE;
  Pattern: TFirePixels;
  X, Y: Integer;
  Shade: Byte;
begin
  Result := False;
  try
    Inc(GPUCalls);
    if FailShader then Exit;
    Check((CodeSize > 4) and (PCardinal(Code)^ = $43425844), 'embedded D3D shader bytecode');
    Check(ConstantSize = SizeOf(TFireScene), 'constant buffer size');
    ShaderFieldCount := Trunc(PFireScene(Constants).Info.X);
    if PixelShader = nil then
      CheckHR(Device.CreatePixelShader(Code, CodeSize, nil, PixelShader), 'pixel shader create');
    Desc := Default(D3D11_TEXTURE2D_DESC);
    Desc.Width := ImageWidth;
    Desc.Height := ImageHeight;
    Desc.MipLevels := 1;
    Desc.ArraySize := 1;
    Desc.Format := DXGI_FORMAT_R8G8B8A8_UNORM;
    Desc.SampleDesc.Count := 1;
    Desc.Usage := D3D11_USAGE_DEFAULT;
    Desc.BindFlags := D3D11_BIND_RENDER_TARGET;
    CheckHR(Device.CreateTexture2D(Desc, nil, TargetTexture), 'shader output texture');
    CheckHR(Device.CreateRenderTargetView(TargetTexture, nil, TargetView), 'shader output view');
    if ResourceCount > 0 then
    begin
      Check((ResourceCount = 1) and (string(Resources^) = 'resource:SYNC_FireFX.Background'),
        'framebuffer texture binding');
      SetLength(Pattern, Scene.Width*Scene.Height);
      for Y := 0 to Scene.Height-1 do
        for X := 0 to Scene.Width-1 do
        begin
          Shade := 25+((X div 5 + Y div 5) and 1)*190;
          Pattern[Y*Scene.Width+X].R := Shade;
          Pattern[Y*Scene.Width+X].G := Shade;
          Pattern[Y*Scene.Width+X].B := Shade;
          Pattern[Y*Scene.Width+X].A := 255;
        end;
      Desc.Width := Scene.Width;
      Desc.Height := Scene.Height;
      Desc.BindFlags := D3D11_BIND_SHADER_RESOURCE;
      Data := Default(D3D11_SUBRESOURCE_DATA);
      Data.pSysMem := @Pattern[0];
      Data.SysMemPitch := Scene.Width*SizeOf(TPIXEL_RGBA);
      CheckHR(Device.CreateTexture2D(Desc, @Data, Background), 'background texture');
      CheckHR(Device.CreateShaderResourceView(Background, nil, BackgroundView), 'background view');
    end;
    Desc.Width := ImageWidth;
    Desc.Height := ImageHeight;
    Desc.Usage := D3D11_USAGE_STAGING;
    Desc.BindFlags := 0;
    Desc.CPUAccessFlags := D3D11_CPU_ACCESS_READ;
    CheckHR(Device.CreateTexture2D(Desc, nil, Staging), 'readback texture');
    BufferDesc := Default(D3D11_BUFFER_DESC);
    BufferDesc.ByteWidth := ConstantSize;
    BufferDesc.Usage := D3D11_USAGE_IMMUTABLE;
    BufferDesc.BindFlags := D3D11_BIND_CONSTANT_BUFFER;
    Data := Default(D3D11_SUBRESOURCE_DATA);
    Data.pSysMem := Constants;
    CheckHR(Device.CreateBuffer(BufferDesc, @Data, Buffer), 'shader constants');
    Viewport := Default(D3D11_VIEWPORT);
    Viewport.Width := ImageWidth;
    Viewport.Height := ImageHeight;
    Viewport.MaxDepth := 1;
    Context.RSSetViewports(1, @Viewport);
    Context.IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    Context.OMSetRenderTargets(1, TargetView, nil);
    Context.VSSetShader(VertexShader, nil, 0);
    Context.PSSetShader(PixelShader, nil, 0);
    Context.PSSetConstantBuffers(0, 1, Buffer);
    Context.PSSetShaderResources(0, 1, BackgroundView);
    Context.Draw(3, 0);
    Context.OMSetRenderTargets(0, TargetView, nil);
    Context.CopyResource(Staging, TargetTexture);
    CheckHR(Context.Map(Staging, 0, D3D11_MAP_READ, 0, Mapped), 'shader readback map');
    try
      SetLength(Output, ImageWidth*ImageHeight);
      for Y := 0 to ImageHeight-1 do
        Move((PByte(Mapped.pData)+Y*Integer(Mapped.RowPitch))^,
          Output[Y*ImageWidth], ImageWidth*SizeOf(TPIXEL_RGBA));
    finally
      Context.Unmap(Staging, 0);
    end;
    Result := True;
  except
    on E: Exception do Writeln('D3D callback: ', E.Message);
  end;
end;

function Render(Frame: Integer; Power: Double): TImageStats;
var
  I: Integer;
  Pixel: TPIXEL_RGBA;
  SavedParam: TOBJECT_IMAGE_PARAM;
begin
  Result := Default(TImageStats);
  Obj.Frame := Frame;
  Obj.Time := Frame/Scene.Rate;
  SetTrack(ftPower, Power);
  SavedParam := ImageParam;
  Check(Table.Func_Proc_Video(@Video) <> 0, 'render callback');
  ImageLeft := Round((Scene.Width-ImageWidth)*0.5-(ImageParam.CX-SavedParam.CX));
  ImageTop := Round((Scene.Height-ImageHeight)*0.5-(ImageParam.CY-SavedParam.CY));
  // コールバックごとにホストから元の画像パラメータが渡る状況を再現する。
  ImageParam.CX := SavedParam.CX;
  ImageParam.CY := SavedParam.CY;
  Check(CompareMem(@SavedParam, @ImageParam, SizeOf(ImageParam)), 'host placement parameters preserved');
  for I := 0 to High(Output) do
  begin
    Pixel := Output[I];
    Inc(Result.Alpha, Pixel.A);
    Inc(Result.Blue, Pixel.B*Pixel.A);
    Inc(Result.Red, Pixel.R*Pixel.A);
    Result.X := Result.X+(ImageLeft+I mod ImageWidth)*Pixel.A;
  end;
  if Result.Alpha > 0 then Result.X := Result.X/Result.Alpha;
end;

procedure Preview(const FileName: string; GPU: Boolean; Background: Byte = 0);
var
  Bitmap: TBitmap;
  PNG: TPngImage;
  Row: PByte;
  X, Y, I, Back: Integer;
  P: TPIXEL_RGBA;
begin
  Bitmap := TBitmap.Create;
  PNG := TPngImage.Create;
  try
    Bitmap.PixelFormat := pf24bit;
    Bitmap.SetSize(ImageWidth, ImageHeight);
    for Y := 0 to ImageHeight-1 do
    begin
      Row := Bitmap.ScanLine[Y];
      for X := 0 to ImageWidth-1 do
      begin
        I := Y*ImageWidth+X;
        P := Output[I];
        Back := Background*(255-P.A) div 255;
        if not GPU then
        begin
          P.B := P.B*P.A div 255;
          P.G := P.G*P.A div 255;
          P.R := P.R*P.A div 255;
        end;
        Row[X*3] := P.B+Back;
        Row[X*3+1] := P.G+Back;
        Row[X*3+2] := P.R+Back;
      end;
    end;
    PNG.Assign(Bitmap);
    PNG.SaveToFile(IncludeTrailingPathDelimiter(OutputPath)+FileName+'.png');
  finally
    PNG.Free;
    Bitmap.Free;
  end;
end;

procedure CheckCompactFrame(Frame: Integer; Power: Double);
var
  Compact, Full: TImageStats;
  Pixels: TFirePixels;
  Left, Top, Width, Height, Y: Integer;
  OriginalParam: POBJECT_IMAGE_PARAM;
begin
  Compact := Render(Frame, Power);
  Pixels := Copy(Output);
  Left := ImageLeft;
  Top := ImageTop;
  Width := ImageWidth;
  Height := ImageHeight;
  Check((Width < Scene.Width) and (Height < Scene.Height) and (Compact.Alpha > 0),
    'compact nonempty image');
  OriginalParam := Video.Param;
  Video.Param := nil;
  try
    Full := Render(Frame, Power);
  finally
    Video.Param := OriginalParam;
  end;
  Check((ImageWidth = Scene.Width) and (ImageHeight = Scene.Height) and
    (Left >= 0) and (Top >= 0) and (Left+Width <= ImageWidth) and (Top+Height <= ImageHeight),
    'compact image is within the full reference');
  Check(Full.Alpha = Compact.Alpha, 'compact output preserves total alpha');
  for Y := 0 to Height-1 do
    Check(CompareMem(@Pixels[Y*Width], @Output[(Top+Y)*ImageWidth+Left],
      Width*SizeOf(TPIXEL_RGBA)), 'compact image matches the full render at its original position');
  Writeln(Format('Object image: %dx%d at (%d, %d) within %dx%d',
    [Width, Height, Left, Top, Scene.Width, Scene.Height]));
end;

procedure TestObjectArea;
var
  I, Above, OriginalWidth, OriginalHeight: Integer;
  OriginalParam: TOBJECT_IMAGE_PARAM;
begin
  Apply(Ord(fpCandle));
  OriginalWidth := Scene.Width;
  OriginalHeight := Scene.Height;
  OriginalParam := ImageParam;
  try
    Scene.Width := W+1;
    Scene.Height := H+1;
    ImageParam.CX := -13.25;
    ImageParam.CY := 20.75;
    ImageParam.RZ := 27;
    CheckCompactFrame(17, 100);
    Check((Render(0, 0).Alpha = 0) and (ImageWidth = 1) and (ImageHeight = 1),
      'empty frame uses a transparent pixel');
    Scene.Width := 151;
    Scene.Height := 103;
    SetTrack(ftFireScale, 200);
    Render(17, 100);
    Above := 0;
    for I := 0 to Min(-ImageTop, ImageHeight)*ImageWidth-1 do
      Inc(Above, Output[I].A);
    Check((ImageTop < 0) and (Above > 1000), 'flame extends beyond the reference scene');
  finally
    Scene.Width := OriginalWidth;
    Scene.Height := OriginalHeight;
    ImageParam := OriginalParam;
    SetTrack(ftFireScale, 100);
  end;
end;

procedure TestCPU;
var
  Base, Other: TImageStats;
  Image: TFirePixels;
  I, J: Integer;
  PresetAlpha: array[TFirePreset] of Int64;
  PresetValue: TFirePreset;
begin
  Base := Render(17, 100);
  Check((Base.Alpha > 100000) and (Base.Red > Base.Blue) and (Output[0].A = 0), 'initial candle');
  Image := Copy(Output);
  Check(Render(32, 100).Alpha <> Base.Alpha, 'time-varying flame');
  Render(17, 100);
  Check(CompareMem(@Image[0], @Output[0], Length(Image)*4), 'seek determinism');
  Check(Render(0, 0).Alpha = 0, 'fully extinguished initial frame');
  Other := Render(0, 1);
  PFILTER_ITEM_SELECT(ItemNamed('点火方式')).Value := Ord(fiInstant);
  Check(Render(0, 1).Alpha > Other.Alpha, 'instant ignition skips the local flame ramp');
  Apply(Ord(fpCandle));
  Preset.Value := Ord(fpStove);
  Check(Render(17, 100).Alpha = Base.Alpha, 'selector alone preserves settings');
  SetTrack(ftPower, 37.25);
  FailureItem := '発光強度';
  Apply(Ord(fpStove));
  FailureItem := '';
  Check(PFILTER_ITEM_SELECT(ItemNamed('配置方式')).Value = Ord(flSingle), 'preset rollback');
  Apply(Ord(fpStove));
  Other := Render(0, 100);
  Check((Other.Blue > Other.Red) and (Abs(Other.X-(Scene.Width-1)*0.5) < 10),
    'blue ring centered in the generated image');

  Scene.Height := H*2;
  for PresetValue := Low(TFirePreset) to High(TFirePreset) do
  begin
    Apply(Ord(PresetValue));
    Base := Render(25, 100);
    Check(Base.Alpha > 1000, 'active preset '+IntToStr(Ord(PresetValue)));
    if PresetValue = fpBurner then
      Check((PFILTER_ITEM_TRACK(ItemNamed(FIRE_TRACKS[ftLean].Name)).Value = 0) and
        (Abs(Base.X-(Scene.Width-1)*0.5) < 5), 'default gas burner flame is upright');
    PresetAlpha[PresetValue] := Base.Alpha;
    Preview(Format('preset-%.2d', [Ord(PresetValue)]), False);
  end;
  Scene.Height := H;
  for I := 0 to Ord(High(TFirePreset)) do
    for J := I+1 to Ord(High(TFirePreset)) do
      Check(PresetAlpha[TFirePreset(I)] <> PresetAlpha[TFirePreset(J)], 'distinct preset images');

  Apply(Ord(fpStove));
  Check(Render(0, 0.74).Alpha > 0, 'ignition spark burst');
  Base := Render(0, 1);
  Other := Render(0, 1.55);
  Check((Base.Alpha > 0) and (Other.Alpha > Base.Alpha) and
    (Render(0, 2).Alpha > Other.Alpha), 'ordered stove ignition');
  TimelineMode := 2;
  Check(Render(0, 0.75).Alpha = 0, 'no ignition sparks while cooling through the ignition range');
  TimelineMode := 3;
  Check(Render(0, 0.75).Alpha = 0, 'unknown track direction suppresses ignition sparks');
  TimelineMode := 1;
  Check(Render(30, 0).Alpha = 0, 'completely extinguished stove');
  Apply(Ord(fpCandle));
  Check(Render(36, 0).Alpha > 1000, 'extinction smoke after power reaches zero');
  Image := Copy(Output);
  Preview('extinction-smoke', False);
  Check(Render(140, 0).Alpha = 0, 'expired smoke');
  Render(36, 0);
  Check(CompareMem(@Image[0], @Output[0], Length(Image)*4), 'smoke seek determinism');
  Apply(Ord(fpCharcoal));
  Check(Render(60, 0).Alpha > 0, 'remaining embers');
  Check(Render(370, 0).Alpha = 0, 'expired embers');
  TimelineMode := 0;

  Apply(Ord(fpStove));
  Base := Render(25, 100);
  PFILTER_ITEM_SELECT(ItemNamed('干渉形状')).Value := Ord(foRound);
  SetTrack(ftObstacleY, -21);
  SetTrack(ftObstacleWidth, 168);
  SetTrack(ftObstacleDepth, 172);
  SetTrack(ftWrap, 0);
  Check(Render(25, 100).Alpha < Base.Alpha, 'obstacle collision');
  Base := Render(25, 100);
  SetTrack(ftWrap, 120);
  Check(Render(25, 100).Alpha > Base.Alpha, 'obstacle deflection');
  Preview('stove-obstacle', False);
  Writeln('CPU: defaults, 12 presets, controls, seek, ignition, smoke, embers, collision passed');
end;

procedure TestFireScale;
var
  Base, Small, Large: TImageStats;
  Style: PFILTER_ITEM_SELECT;
  Scale: PFILTER_ITEM_TRACK;
  Image: TFirePixels;
begin
  Style := ItemNamed('描画スタイル');
  Scale := ItemNamed('火拡大率');
  Apply(Ord(fpCandle));
  SetTrack(ftGlow, 0);
  Base := Render(17, 100);
  Image := Copy(Output);
  SetTrack(ftFireScale, 50);
  Small := Render(17, 100);
  SetTrack(ftFireScale, 200);
  Large := Render(17, 100);
  Check((Small.Alpha > 0) and (Small.Alpha < Base.Alpha*0.30) and
    (Large.Alpha > Base.Alpha*3.5), 'fire scale changes both flame dimensions');
  Check(Abs(Large.X-Base.X) < 5, 'fire scales around its source');
  SetTrack(ftFireScale, 0);
  Check(Render(17, 100).Alpha = 0, 'zero fire scale hides the flame');
  SetTrack(ftFireScale, 100);
  Render(17, 100);
  Check(CompareMem(@Image[0], @Output[0], Length(Image)*SizeOf(TPIXEL_RGBA)),
    '100 percent fire scale restores the frame');

  SetTrack(ftFireScale, 500);
  Base := Render(17, 100);
  PFILTER_ITEM_SELECT(ItemNamed('干渉形状')).Value := Ord(foBox);
  SetTrack(ftObstacleY, -137);
  SetTrack(ftObstacleHeight, 1);
  SetTrack(ftWrap, 0);
  Check(Render(17, 100).Alpha < Base.Alpha*0.75, 'enlarged flames hit a thin obstacle');

  Scale.Value := 75;
  Style.Value := Ord(fdsAnime);
  Apply(Ord(fpIncense));
  Check((Scale.Value = 75) and (Style.Value = Ord(fdsAnime)), 'preset preserves scale and style');
  Check(Render(25, 100).Alpha > 1000, 'incense smoke and embers rendered in anime mode');
  Image := Copy(Output);
  SetTrack(ftFireScale, 0);
  Render(25, 100);
  Check(CompareMem(@Image[0], @Output[0], Length(Image)*SizeOf(TPIXEL_RGBA)),
    'fire scale does not resize smoke or embers');
  Scale.Value := 100;
  Style.Value := Ord(fdsReal);
  Writeln('CPU: fire scale, fixed source position, preset independence passed');
end;

procedure TestPresetFireDimensions(GPU: Boolean);
var
  PresetValue: TFirePreset;
  OriginalWidth, OriginalHeight, Before: Integer;

  function MeasureFire(Scale: Integer; SavePreview: Boolean): TSize;
  var
    I, X, Y, Left, Top, Right, Bottom: Integer;
  begin
    SetTrack(ftFireScale, Scale);
    Render(25, 100);
    Left := ImageWidth;
    Top := ImageHeight;
    Right := -1;
    Bottom := -1;
    for I := 0 to High(Output) do
      if Output[I].A >= 5 then
      begin
        X := I mod ImageWidth;
        Y := I div ImageWidth;
        Left := Min(Left, X);
        Top := Min(Top, Y);
        Right := Max(Right, X);
        Bottom := Max(Bottom, Y);
      end;
    Result.cx := Max(0, Right-Left+1);
    Result.cy := Max(0, Bottom-Top+1);
    if SavePreview then Preview(Format('fireplace-scale-%d', [Scale]), GPU, 224);
  end;

  procedure CheckDimensions(PresetValue: TFirePreset; Style: TFireDrawStyle);
  var
    Small, Normal, Large: TSize;
    ToleranceX, ToleranceY: Double;
    LabelText: string;
    SavePreview: Boolean;
  begin
    Apply(Ord(PresetValue));
    PFILTER_ITEM_SELECT(ItemNamed('描画スタイル')).Value := Ord(Style);
    PFILTER_ITEM_SELECT(ItemNamed('煙の発生方式')).Value := Ord(fmNone);
    PFILTER_ITEM_CHECK(ItemNamed('火の粉を有効にする')).Value := 0;
    PFILTER_ITEM_CHECK(ItemNamed('赤熱を有効にする')).Value := 0;
    SetTrack(ftGlow, 0);
    SavePreview := GPU and (PresetValue = fpFireplace) and (Style = fdsReal);
    Normal := MeasureFire(100, SavePreview);
    if PresetValue = fpIncense then
    begin
      Check((Normal.cx = 0) and (Normal.cy = 0), 'incense has no flame to resize');
      Exit;
    end;
    Small := MeasureFire(50, SavePreview);
    Large := MeasureFire(150, SavePreview);
    ToleranceX := Max(2.0, Normal.cx*0.12);
    ToleranceY := Max(2.0, Normal.cy*0.15);
    LabelText := Format('preset %d, style %d: 50/100/150 percent = %dx%d / %dx%d / %dx%d',
      [Ord(PresetValue), Ord(Style), Small.cx, Small.cy, Normal.cx, Normal.cy, Large.cx, Large.cy]);
    Writeln(LabelText);
    Check((Small.cx > 0) and (Abs(Small.cx-Normal.cx*0.5) <= ToleranceX) and
      (Abs(Large.cx-Normal.cx*1.5) <= ToleranceX), 'fire width: '+LabelText);
    Check((Small.cy > 0) and (Abs(Small.cy-Normal.cy*0.5) <= ToleranceY) and
      (Abs(Large.cy-Normal.cy*1.5) <= ToleranceY), 'fire height: '+LabelText);
  end;

begin
  OriginalWidth := Scene.Width;
  OriginalHeight := Scene.Height;
  Scene.Width := 1200;
  Scene.Height := 1440;
  Before := CPUCalls;
  try
    CheckDimensions(fpFireplace, fdsReal);
    for PresetValue := Low(TFirePreset) to High(TFirePreset) do
      if PresetValue <> fpFireplace then CheckDimensions(PresetValue, fdsReal);
    CheckDimensions(fpFireplace, fdsIllustration);
    CheckDimensions(fpFireplace, fdsAnime);
    if GPU then Check(CPUCalls = Before, 'dimension checks ran on the GPU');
  finally
    Scene.Width := OriginalWidth;
    Scene.Height := OriginalHeight;
    SetTrack(ftFireScale, 100);
    PFILTER_ITEM_SELECT(ItemNamed('描画スタイル')).Value := Ord(fdsReal);
  end;
end;

procedure TestDrawingStyles;
var
  Selector: PFILTER_ITEM_SELECT;
  Style: TFireDrawStyle;
  CPUImage: TFirePixels;
  Stats: array[TFireDrawStyle] of TImageStats;
  CPU, GPU: TPIXEL_RGBA;
  I, Before, DarkPixels: Integer;
  AlphaError, RedError: Int64;
begin
  Selector := ItemNamed('描画スタイル');
  Apply(Ord(fpCandle));
  SetTrack(ftGlow, 0);
  SetTrack(ftFireScale, 150);
  for Style := Low(TFireDrawStyle) to High(TFireDrawStyle) do
  begin
    Selector.Value := Ord(Style);
    Video.ExecPixelshaderData := nil;
    Stats[Style] := Render(17, 100);
    CPUImage := Copy(Output);
    Before := CPUCalls;
    Video.ExecPixelshaderData := ExecShader;
    Render(17, 100);
    Check((CPUCalls = Before) and (Stats[Style].Alpha > 100000), 'GPU style path');
    AlphaError := 0;
    RedError := 0;
    DarkPixels := 0;
    for I := 0 to High(Output) do
    begin
      CPU := CPUImage[I];
      GPU := Output[I];
      Inc(AlphaError, Abs(Integer(CPU.A)-GPU.A));
      Inc(RedError, Abs(CPU.R*CPU.A div 255-GPU.R));
      if (CPU.A > 80) and (CPU.R < 75) and (CPU.G < 75) and (CPU.B < 75) then
        Inc(DarkPixels);
    end;
    Check((AlphaError < Stats[Style].Alpha*0.02) and (RedError < Stats[Style].Alpha*0.03),
      'CPU/GPU style color and contour match');
    Check((DarkPixels > 40) = (Style <> fdsReal), 'outline present only in stylized modes');
    Preview(Format('style-%d-candle', [Ord(Style)]), True, 224);
  end;
  Check((Stats[fdsReal].Red <> Stats[fdsIllustration].Red) and
    (Stats[fdsIllustration].Red <> Stats[fdsAnime].Red), 'three distinct styles');
  SetTrack(ftFireScale, 100);
  Apply(Ord(fpCampfire));
  for Style := Low(TFireDrawStyle) to High(TFireDrawStyle) do
  begin
    Selector.Value := Ord(Style);
    Check(Render(25, 100).Alpha > 100000, 'overlapping flames in each drawing style');
    Preview(Format('style-%d-campfire', [Ord(Style)]), True, 224);
  end;
  Selector.Value := Ord(fdsReal);
  Writeln('CPU and GPU: real, illustration and anime styles at 150% passed');
end;

procedure TestGPU;
var
  CPU, GPU: TImageStats;
  Before, I, X, Y, Undistorted, Shifted: Integer;
  OriginalParam: TOBJECT_IMAGE_PARAM;
  Timer: TStopwatch;
begin
  StartGPU;
  Apply(Ord(fpStove));
  CPU := Render(19, 100);
  Before := CPUCalls;
  Video.ExecPixelshaderData := ExecShader;
  GPU := Render(19, 100);
  Check((CPUCalls = Before) and (GPUCalls = 1) and (ShaderFieldCount >= 24),
    Format('active GPU render path (CPU delta %d, GPU %d, fields %d)',
      [CPUCalls-Before, GPUCalls, ShaderFieldCount]));
  Check(Abs(CPU.Alpha-GPU.Alpha) < CPU.Alpha*0.018, 'CPU/GPU alpha matches');
  Preview('stove-gpu', True);
  Apply(Ord(fpBurner));
  GPU := Render(0, 100);
  Check((GPU.Alpha > 1000) and (Abs(GPU.X-(Scene.Width-1)*0.5) < 5),
    'default gas burner flame starts upright on GPU');
  Apply(Ord(fpCandle));
  SetTrack(ftDensity, 0);
  Video.CopyImageResource := CopyBackground;
  Video.GetImageResourceSize := BackgroundSize;
  Video.GetOutputImageParam := OutputTransform;
  Check((Render(19, 100).Alpha = 0) and (CopyCalls = 0), 'disabled haze bypasses the framebuffer');
  PFILTER_ITEM_CHECK(ItemNamed('陽炎を有効にする')).Value := 1;
  SetTrack(ftHazeStrength, 135);
  Check((Render(19, 100).Alpha > 10000) and (CopyCalls = 1), 'haze with real texture samples');
  Shifted := 0;
  for I := 0 to High(Output) do
  begin
    X := ImageLeft+I mod ImageWidth;
    Y := ImageTop+I div ImageWidth;
    Undistorted := 25+((X div 5 + Y div 5) and 1)*190;
    if (Output[I].A > 60) and
      (Abs(Output[I].R-Undistorted*Output[I].A/255) > 5) then Inc(Shifted);
  end;
  Check(Shifted > 100, 'haze displaces the checkerboard samples');
  Preview('haze-gpu', True);
  CheckCompactFrame(19, 100);
  Video.CopyImageResource := nil;
  Check((Render(19, 100).Alpha = 0) and (ImageWidth = 1) and (ImageHeight = 1),
    'unavailable background does not enlarge the object');
  Check(CPUCalls = Before, 'GPU test frames did not fall back');
  Video.CopyImageResource := CopyBackground;
  FailShader := True;
  try
    Check((Render(19, 100).Alpha = 0) and (ImageWidth = 1) and (ImageHeight = 1) and
      (CPUCalls = Before+1), 'GPU fallback replaces the haze-sized output with the CPU image');
  finally
    FailShader := False;
  end;
  TestObjectArea;
  Writeln('GPU (', DriverLabel, '): shader, CPU parity, framebuffer haze passed');
  TestDrawingStyles;
  TestPresetFireDimensions(True);

  if ParamStr(3) = '--benchmark' then
  begin
    Scene.Width := 1920;
    Scene.Height := 1080;
    Apply(Ord(fpBlaze));
    OriginalParam := ImageParam;
    Video.ExecPixelshaderData := nil;
    Timer := TStopwatch.StartNew;
    for I := 1 to 10 do
    begin
      Obj.Time := I/30;
      Check(Table.Func_Proc_Video(@Video) <> 0, 'CPU benchmark');
      ImageParam := OriginalParam;
    end;
    Writeln(Format('CPU blaze 1080p: %.1f ms/frame', [Timer.Elapsed.TotalMilliseconds/10]));
    Video.ExecPixelshaderData := ExecShader;
    Timer := TStopwatch.StartNew;
    for I := 1 to 10 do
    begin
      Obj.Time := I/30;
      Check(Table.Func_Proc_Video(@Video) <> 0, 'GPU benchmark');
      ImageParam := OriginalParam;
    end;
    Writeln(Format('GPU blaze 1080p including readback: %.1f ms/frame', [Timer.Elapsed.TotalMilliseconds/10]));
  end;
end;

procedure Run;
var
  Module: HMODULE;
  Required: TRequiredVersion;
  Initialize: TInitialize;
  Uninitialize: TUninitialize;
  GetTable: TGetTable;
  P: Pointer;
  Name, Kind: string;
  I, Groups: Integer;
  ScaleTrack: PFILTER_ITEM_TRACK;
  StyleSelector: PFILTER_ITEM_SELECT;
begin
  OutputPath := ParamStr(2);
  Module := LoadLibrary(PWideChar(ParamStr(1)));
  Check(Module <> 0, 'load production AUF2');
  try
    CheckShaderResource(Module);
    Required := TRequiredVersion(GetProcAddress(Module, 'RequiredVersion'));
    Initialize := TInitialize(GetProcAddress(Module, 'InitializePlugin'));
    Uninitialize := TUninitialize(GetProcAddress(Module, 'UninitializePlugin'));
    GetTable := TGetTable(GetProcAddress(Module, 'GetFilterPluginTable'));
    Check(Assigned(Required) and Assigned(Initialize) and Assigned(Uninitialize) and Assigned(GetTable),
      'four SDK exports');
    Check((Required() = 2011600) and (Initialize(2011500) = 0) and (Initialize(Required()) <> 0),
      'version gate');
    Table := GetTable;
    Check((Table <> nil) and (string(Table.Name) = FIRE_EFFECT_NAME) and (string(Table.Label_) = 'SYNC') and
      (Table.Flag = FILTER_FLAG_VIDEO or FILTER_FLAG_INPUT or FILTER_FLAG_USERDATA) and
      not Assigned(Table.Func_Proc_Audio), 'standalone media object registration');
    Items := TDictionary<string, Pointer>.Create;
    try
      Groups := 0;
      for I := 0 to 127 do
      begin
        P := PPointer(Table.Items)[I];
        if P = nil then Break;
        Kind := ItemKind(P);
        Name := PFILTER_ITEM_TRACK(P).Name;
        if Kind = 'group' then
        begin
          Check(Name <> '基本設定', 'base placement group is absent');
          if Name <> '' then Inc(Groups);
        end
        else Items.Add(Name, P);
      end;
      Check((I < 128) and (Groups = 13), '13 closed groups and terminator');
      Check(not (Items.ContainsKey('X') or Items.ContainsKey('Y') or Items.ContainsKey('Z') or
        Items.ContainsKey('拡大率') or Items.ContainsKey('透明度')), 'base placement items are absent');
      Preset := ItemNamed('プリセット選択');
      Button := ItemNamed('設定');
      Check((Preset.Value = 0) and (ChoiceItem(Preset, 12).Name = nil), '12 preset choices');
      Check(PFILTER_ITEM_TRACK(ItemNamed('火力')).Step = 0.01, 'power step');
      ScaleTrack := ItemNamed('火拡大率');
      Check((ScaleTrack.Value = 100) and (ScaleTrack.S = 0) and (ScaleTrack.E = 500) and
        (ScaleTrack.Step = 0.1), 'fire scale default and range');
      StyleSelector := ItemNamed('描画スタイル');
      Check((StyleSelector.Value = Ord(fdsReal)) and (ChoiceItem(StyleSelector, 3).Name = nil),
        'real default and three drawing styles');
      for var Style := Low(TFireDrawStyle) to High(TFireDrawStyle) do
        Check((ChoiceItem(StyleSelector, Ord(Style)).Value = Ord(Style)) and
          (string(ChoiceItem(StyleSelector, Ord(Style)).Name) = FIRE_DRAW_STYLE_NAMES[Style]),
          'drawing style name and value');
      Check(Table.Func_Proc_Video(nil) = 0, 'invalid callback rejected');
      Scene.Width := W;
      Scene.Height := H;
      Scene.Rate := 30;
      Scene.Scale := 1;
      Obj.Layer := 3;
      Obj.FrameS := 19;
      Obj.FrameE := 519;
      Edit.FindObject := FindObject;
      Edit.GetObjectTrackValue := ReadPower;
      Edit.GetObjectItemValue := GetValue;
      Edit.SetObjectItemValue := SetValue;
      Video.Scene := @Scene;
      Video.Object_ := @Obj;
      Video.Edit := @Edit;
      Video.Param := @ImageParam;
      ImageParam.X := 108;
      ImageParam.Y := 65;
      ImageParam.Z := 13;
      ImageParam.SX := 0.81;
      ImageParam.SY := 0.81;
      ImageParam.Alpha := 0.86;
      Video.SetImageData := SetImage;
      Video.UserData := Table.Func_Create(1);
      Check(Video.UserData <> nil, 'effect userdata');
      ApplyTarget := FIRE_EFFECT_NAME+':0';
      try
        TestCPU;
        TestFireScale;
        TestObjectArea;
        TestPresetFireDimensions(False);
        TestGPU;
      finally
        Table.Func_Destroy(1, Video.UserData);
      end;
    finally
      Items.Free;
      Uninitialize;
    end;
  finally
    FreeLibrary(Module);
  end;
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      Writeln(E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
