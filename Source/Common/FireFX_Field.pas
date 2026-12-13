unit FireFX_Field;

// Copyright (c) 2026 VRAMの魔術師
// SPDX-License-Identifier: GPL-3.0-only
// D3D11とCPUで共通の火炎・粒子フィールドを定義し、CPUの代替描画を行う。

{$ALIGN 4}

interface

uses System.Types, AviUtl2FilterTypes, FireFX_Settings;

const
  FIRE_MAX_FIELDS = 480;
  FIRE_MAX_SIDE = 16384;
  FIRE_MAX_PIXELS = 33554432;
  FIRE_NO_CLIP = -1E8;

type
  TFirePixels = TArray<TPIXEL_RGBA>;
  TFireVector = record
    X, Y, Z, W: Single;
  end;
  TFireFieldKind = (fkFlame, fkSmoke, fkGlow, fkSpark, fkEmber);
  TFireField = record
    Bounds, Axis, Shape, Detail, Core, Middle, Outer, Clip: TFireVector;
  end;
  PFireScene = ^TFireScene;
  // 16バイト単位。Source/Shaders/FireFX.hlsl の定数バッファと同一の配置。
  TFireScene = record
    Info: TFireVector; // X=フィールド数、Y=TFireDrawStyle、Z/W=基準シーン寸法
    Bounds, Haze, HazeParams, BackgroundX, BackgroundY: TFireVector;
    ImageOffset: TFireVector; // シェーダーの画像左上を基準シーン座標に戻すX/Y
    Fields: array[0..FIRE_MAX_FIELDS-1] of TFireField;
  end;

function Vector(X, Y, Z, W: Single): TFireVector; inline;
function RGBVector(Color: Cardinal; W: Single = 0): TFireVector; inline;
function Sat(Value: Single): Single; inline;
function Blend(A, B, T: Single): Single; inline;
function Smooth(A, B, Value: Single): Single; inline;
// 符号付きの格子座標と固定シードから、フレーム履歴に依存しない値を生成する。
function FireRandom(X, Y, Seed: Integer): Single;
function FireNoise(X, Y: Single; Seed: Integer): Single;

// 基準シーン座標で、描画に必要な範囲を右端・下端を含まない整数矩形で返す。
function FireImageArea(const Scene: TFireScene; HasHaze, CanOffset: Boolean): TRect;

// Areaの領域をSetImageData用のストレートαのRGBAへ描画する。配列は呼出側が再利用する。
procedure RasterFire(const Scene: TFireScene; const Area: TRect;
  var Pixels, Scratch: TFirePixels);

implementation

uses System.Math;

function Vector(X, Y, Z, W: Single): TFireVector;
begin
  Result.X := X;
  Result.Y := Y;
  Result.Z := Z;
  Result.W := W;
end;

function RGBVector(Color: Cardinal; W: Single): TFireVector;
begin
  Result := Vector((Color shr 16 and 255)/255, (Color shr 8 and 255)/255,
    (Color and 255)/255, W);
end;

function Sat(Value: Single): Single;
begin
  Result := EnsureRange(Value, 0.0, 1.0);
end;

function Blend(A, B, T: Single): Single;
begin
  Result := A + (B-A)*T;
end;

function Smooth(A, B, Value: Single): Single;
var
  T: Single;
begin
  T := Sat((Value-A)/(B-A));
  Result := T*T*(3-2*T);
end;

{$IFOPT Q+}{$DEFINE FIREFX_RESTORE_Q}{$ENDIF}
{$IFOPT R+}{$DEFINE FIREFX_RESTORE_R}{$ENDIF}
{$Q-}{$R-}
function FireRandom(X, Y, Seed: Integer): Single;
var
  Hash: Cardinal;
begin
  Hash := Cardinal(X)*$9E3779B1 xor Cardinal(Y)*$85EBCA77 xor Cardinal(Seed)*$C2B2AE3D;
  Hash := (Hash xor (Hash shr 16))*$7FEB352D;
  Hash := (Hash xor (Hash shr 15))*$846CA68B;
  Result := ((Hash xor (Hash shr 16)) shr 8)/16777216.0;
end;
{$IFDEF FIREFX_RESTORE_Q}{$Q+}{$UNDEF FIREFX_RESTORE_Q}{$ENDIF}
{$IFDEF FIREFX_RESTORE_R}{$R+}{$UNDEF FIREFX_RESTORE_R}{$ENDIF}

function FireNoise(X, Y: Single; Seed: Integer): Single;
var
  IX, IY: Integer;
  U, V: Single;
begin
  IX := Floor(X);
  IY := Floor(Y);
  U := X-IX;
  V := Y-IY;
  U := U*U*(3-2*U);
  V := V*V*(3-2*V);
  Result := Blend(Blend(FireRandom(IX, IY, Seed), FireRandom(IX+1, IY, Seed), U),
    Blend(FireRandom(IX, IY+1, Seed), FireRandom(IX+1, IY+1, Seed), U), V);
end;

function MixColor(const A, B: TFireVector; Weight: Single): TFireVector; inline;
begin
  Result := Vector(Blend(A.X, B.X, Weight), Blend(A.Y, B.Y, Weight),
    Blend(A.Z, B.Z, Weight), 0);
end;

function FlameAt(const F: TFireField; U, V: Single; Seed: Integer): TFireVector;
var
  Edge, Layer, Grain, Radius, Heat, Rim, Body, Core, Fade, Amplitude: Single;
begin
  Result := Default(TFireVector);
  if (V < -0.13) or (V > 1.12) then Exit;
  Amplitude := F.Detail.X;
  U := U - F.Shape.Y*4*V*(1-V);
  // 芯から太くなり、上部では風と上昇する渦に引き伸ばされる。
  Radius := (0.20 + 0.83*Smooth(-0.06, 0.22, V)) *
    (1 - Smooth(0.25, 1.10, V));
  if Abs(U) > Radius + 0.6 + Amplitude*0.55 then Exit;
  Edge := FireNoise(V*4.3-F.Shape.W*0.37, F.Middle.W, Seed)-0.5;
  U := U - Edge*Amplitude*Smooth(0.04, 0.92, V)*0.97;
  if Abs(U) > Radius + 0.52 then Exit;
  Grain := FireNoise(U*2.6, V*(4+F.Detail.Y*8)-F.Shape.W, Seed+17)-0.5;
  Layer := FireNoise(U*6.5+Grain, V*12.5-F.Shape.W*1.61, Seed+29)-0.5;
  Radius := Radius + (Grain*0.21 + Layer*0.09)*Amplitude;
  Rim := Abs(U);
  if F.Detail.Z > 0 then
    Rim := Rim + F.Detail.Z*Smooth(0.34, 0.76, V)*
      (1-Smooth(0.06, 0.53, Rim))*Smooth(0.10, 0.49, Grain+0.35)*0.43;
  Body := 1-Smooth(Radius-(0.11+F.Detail.W*0.16), Radius+0.10+F.Detail.W*0.19, Rim);
  Core := 1-Smooth(0.03, Max(0.13, Radius*0.82), Rim);
  Fade := Smooth(-0.10, 0.025, V)*(1-Smooth(0.81+Grain*0.16, 1.10+Grain*0.18, V));
  Heat := Sat(Core*0.68 + F.Core.W*0.36 - V*0.36 +
    (Grain+Layer*0.43)*(0.33+F.Detail.Y*0.44));
  Result := MixColor(F.Outer, F.Middle, Sat(Body*0.78 + Heat*0.45));
  Result := MixColor(Result, F.Core, Smooth(0.29, 0.82, Heat));
  if F.Outer.X > F.Outer.Z then
    Result := MixColor(Result, Vector(0.32, 0.26, 0.94, 0),
      F.Outer.W*(1-Smooth(-0.04, 0.24, V))*(1-Core*0.42));
  Result.W := Sat(Body*Fade*F.Shape.Z*(0.67+Heat*0.41+Grain*0.21));
end;

// 炎の輪郭と塗り分けはFireFX.hlslのcelFlameAtと同じ式で評価する。
function CelFlameAt(const F: TFireField; U, V, InvLength: Single;
  Seed: Integer; Style: TFireDrawStyle): TFireVector;
var
  Radius, Amplitude, Edge, Grain, Rim, Heat, Distance, Stroke, Feather: Single;
  Fill, Ink: TFireVector;
begin
  Result := Default(TFireVector);
  if (V < -0.13) or (V > 1.12) then Exit;
  Amplitude := F.Detail.X;
  if Style = fdsAnime then Amplitude := Amplitude*0.62;
  U := U - F.Shape.Y*4*V*(1-V);
  Radius := (0.20+0.83*Smooth(-0.06, 0.22, V))*(1-Smooth(0.25, 1.10, V));
  if Abs(U) > Radius+0.6+Amplitude*0.55 then Exit;
  Edge := FireNoise(V*4.3-F.Shape.W*0.37, F.Middle.W, Seed)-0.5;
  U := U-Edge*Amplitude*Smooth(0.04, 0.92, V)*0.97;
  Grain := FireNoise(U*2.3, V*(3+F.Detail.Y*4)-F.Shape.W, Seed+17)-0.5;
  Radius := Radius+Grain*0.18*Amplitude;
  Rim := Abs(U);
  Rim := Rim+F.Detail.Z*Smooth(0.34, 0.76, V)*
    (1-Smooth(0.06, 0.53, Rim))*Smooth(0.10, 0.49, Grain+0.35)*0.34;
  Distance := Min((Radius-Rim)*F.Shape.X, Min(V+0.055, 1.10-V)/InvLength);
  Feather := 0.45+F.Detail.W*0.75;
  if Distance <= -Feather then Exit;
  // 小さい炎にも色が残るよう、画素単位の線幅を炎の幅で制限する。
  Stroke := Min(Min(2.6, Max(0.9, F.Shape.X*0.11)), F.Shape.X*0.32);
  Heat := Sat((1-Rim/Max(0.08, Radius))*0.76+F.Core.W*0.25-V*0.28+
    Grain*(0.10+F.Detail.Y*0.14));
  if Style = fdsIllustration then
  begin
    Fill := MixColor(F.Outer, F.Middle, Smooth(0.35, 0.40, Heat));
    Fill := MixColor(Fill, F.Core, Smooth(0.65, 0.70, Heat));
  end
  else
    Fill := MixColor(F.Middle, F.Core, Smooth(0.58, 0.62, Heat));
  Ink := MixColor(Vector(0.04, 0.025, 0.035, 0), F.Outer, 0.13);
  Result := MixColor(Ink, Fill, Smooth(Stroke-Feather, Stroke+Feather, Distance));
  Result.W := Smooth(-Feather, Feather, Distance)*F.Shape.Z;
end;

function ColorBand(Value: Single; Style: TFireDrawStyle): Single; inline;
begin
  case Style of
    fdsIllustration: Result := 0.5*(Smooth(0.30, 0.36, Value)+Smooth(0.64, 0.70, Value));
    fdsAnime: Result := Smooth(0.47, 0.53, Value);
  else
    Result := Value;
  end;
end;

function SmokeAt(const F: TFireField; U, V: Single; Seed: Integer;
  Style: TFireDrawStyle): TFireVector;
var
  Width, Edge, Grain, Layer: Single;
begin
  Result := Default(TFireVector);
  if (V < -0.05) or (V > 1.02) then Exit;
  Width := 0.20 + V*F.Detail.Y;
  U := U - F.Shape.Y*4*V*(1-V);
  if Abs(U) > Width + 0.65 then Exit;
  Edge := FireNoise(V*4.6-F.Shape.W*0.52, 13.3, Seed)-0.5;
  U := U - Edge*F.Detail.X*Smooth(0.0, 0.7, V);
  Grain := FireNoise(U*3.2 + 7.0, V*6.6 - F.Shape.W, Seed+13);
  Layer := FireNoise(U*7.3 - Grain, V*13 - F.Shape.W*1.4, Seed+27);
  Width := Width*(0.72+Grain*0.48+Layer*0.18);
  Result := MixColor(F.Middle, F.Core, ColorBand(Grain, Style));
  Result.W := (1-Smooth(0.01, Max(0.12, Width), Abs(U)))*
    Smooth(-0.04, 0.13, V)*(1-Smooth(0.36, 1.02, V))*
    F.Shape.Z*(0.20+0.60*Grain+0.20*Layer);
end;

function RadialAt(const F: TFireField; X, Y: Single; Kind: TFireFieldKind;
  Seed: Integer; Style: TFireDrawStyle): TFireVector;
var
  Radius, Falloff, Flecks: Single;
begin
  X := X/F.Axis.Z;
  Y := Y/F.Axis.W;
  Radius := X*X+Y*Y;
  Result := Default(TFireVector);
  if Radius >= 1 then Exit;
  Falloff := 1-Radius;
  Result := MixColor(F.Outer, F.Core, Falloff*Falloff);
  Result.W := F.Shape.Z*Falloff*Falloff*Falloff;
  if Kind = fkEmber then
  begin
    Flecks := FireNoise(X*3.1, Y*3.5-F.Shape.W, Seed);
    Result := MixColor(F.Outer, F.Core, ColorBand(Smooth(0.37, 0.83, Flecks), Style));
    Result.W := F.Shape.Z*Falloff*Falloff*Smooth(0.28, 0.86, Flecks);
  end;
end;

function FieldAt(const F: TFireField; Kind: TFireFieldKind; Style: TFireDrawStyle;
  Seed: Integer; X, Y, InvLength, InvWidth: Single): TFireVector;
var
  DX, DY, U, V, Distance, Halo, Core: Single;
begin
  DX := X-F.Axis.X;
  DY := Y-F.Axis.Y;
  if Kind in [fkGlow, fkEmber] then
    Exit(RadialAt(F, DX, DY, Kind, Seed, Style));
  V := (DX*F.Axis.Z + DY*F.Axis.W)*InvLength*InvLength;
  U := (DX*(-F.Axis.W) + DY*F.Axis.Z)*InvLength*InvWidth;
  case Kind of
    fkFlame:
      if Style = fdsReal then
        Result := FlameAt(F, U, V, Seed)
      else
        Result := CelFlameAt(F, U, V, InvLength, Seed, Style);
    fkSmoke: Result := SmokeAt(F, U, V, Seed, Style);
  else
    Distance := Sqr(U) + Sqr((V-0.5)*2.0);
    Core := 1-Smooth(0.01, 0.23, Distance);
    Halo := (1-Smooth(0.04, 1.0, Distance))*F.Detail.X*0.58;
    Result := MixColor(F.Outer, F.Core, ColorBand(Core, Style));
    Result.W := F.Shape.Z*Sat(Core+Halo);
  end;
  if F.Clip.Z > FIRE_NO_CLIP then
    Result.W := Result.W*Smooth(F.Clip.Z, F.Clip.Z+F.Clip.W, Y);
end;

procedure OverPixel(var Pixel: TPIXEL_RGBA; const Src: TFireVector);
var
  Alpha, Under, Weight: Single;
begin
  if Src.W < 0.002 then Exit;
  Under := Pixel.A*(1-Src.W)/255;
  Alpha := Src.W+Under;
  Weight := Src.W/Alpha;
  Pixel.R := Round(Blend(Pixel.R, Src.X*255, Weight));
  Pixel.G := Round(Blend(Pixel.G, Src.Y*255, Weight));
  Pixel.B := Round(Blend(Pixel.B, Src.Z*255, Weight));
  Pixel.A := Round(Alpha*255);
end;

function FireImageArea(const Scene: TFireScene; HasHaze, CanOffset: Boolean): TRect;
const
  PADDING = 5; // CPUの縮小サンプリングから補間した色も範囲に含める。
var
  Bounds, HazeBounds: TFireVector;
  W, H: Integer;
  Scale: Double;
begin
  W := Trunc(Scene.Info.Z);
  H := Trunc(Scene.Info.W);
  if not CanOffset then Exit(Rect(0, 0, W, H));
  if (Scene.Info.X = 0) and not HasHaze then
    Exit(Rect((W-1) div 2, (H-1) div 2, (W+1) div 2, (H+1) div 2));

  Bounds := Scene.Bounds;
  if HasHaze then
  begin
    HazeBounds := Vector(Scene.Haze.X-Scene.Haze.Z, Scene.Haze.Y-Scene.Haze.W,
      Scene.Haze.X+Scene.Haze.Z, Scene.Haze.Y+Scene.Haze.W);
    if Scene.Info.X = 0 then
      Bounds := HazeBounds
    else
      Bounds := Vector(Min(Bounds.X, HazeBounds.X), Min(Bounds.Y, HazeBounds.Y),
        Max(Bounds.Z, HazeBounds.Z), Max(Bounds.W, HazeBounds.W));
  end;
  Result := Rect(Floor(Bounds.X)-PADDING, Floor(Bounds.Y)-PADDING,
    Ceil(Bounds.Z)+PADDING, Ceil(Bounds.W)+PADDING);
  if (Result.Width <= FIRE_MAX_SIDE) and (Result.Height <= FIRE_MAX_SIDE) and
    (Int64(Result.Width)*Result.Height <= FIRE_MAX_PIXELS) then Exit;

  // 画像上限を超えたときだけ、配置の中心に近い領域を等倍で取り出す。
  Scale := Min(FIRE_MAX_SIDE/Max(Result.Width, Result.Height),
    Sqrt(FIRE_MAX_PIXELS/(Int64(Result.Width)*Result.Height)));
  Scale := Min(1.0, Scale);
  W := Max(1, Floor(Result.Width*Scale));
  H := Max(1, Floor(Result.Height*Scale));
  Result.Left := EnsureRange(Floor((Scene.Info.Z-W)*0.5), Result.Left, Result.Right-W);
  Result.Top := EnsureRange(Floor((Scene.Info.W-H)*0.5), Result.Top, Result.Bottom-H);
  Result.Right := Result.Left+W;
  Result.Bottom := Result.Top+H;
end;

procedure RasterFields(const Scene: TFireScene; Width, Height, OffsetX, OffsetY,
  Step, First, Last: Integer; var Pixels: TFirePixels);
var
  I, X, Y, Left, Top, Right, Bottom, Seed: Integer;
  F: ^TFireField;
  Src: TFireVector;
  Pixel: PPIXEL_RGBA;
  Kind: TFireFieldKind;
  Style: TFireDrawStyle;
  InvLength, InvWidth: Single;
begin
  Style := TFireDrawStyle(Trunc(Scene.Info.Y));
  for I := First to Last do
  begin
    F := @Scene.Fields[I];
    Left := Max(0, Floor((F^.Bounds.X-OffsetX)/Step));
    Top := Max(0, Floor((F^.Bounds.Y-OffsetY)/Step));
    Right := Min(Width-1, Ceil((F^.Bounds.Z-OffsetX)/Step));
    Bottom := Min(Height-1, Ceil((F^.Bounds.W-OffsetY)/Step));
    if (Left > Right) or (Top > Bottom) then Continue;
    Kind := TFireFieldKind(Trunc(F^.Clip.X));
    Seed := Trunc(F^.Clip.Y);
    InvLength := 1/Sqrt(Sqr(F^.Axis.Z)+Sqr(F^.Axis.W));
    InvWidth := 1/F^.Shape.X;
    for Y := Top to Bottom do
    begin
      Pixel := @Pixels[Y*Width+Left];
      for X := Left to Right do
      begin
        Src := FieldAt(F^, Kind, Style, Seed, OffsetX+(X+0.5)*Step,
          OffsetY+(Y+0.5)*Step, InvLength, InvWidth);
        OverPixel(Pixel^, Src);
        Inc(Pixel);
      end;
    end;
  end;
end;

procedure ExpandFields(const Scratch: TFirePixels; ScratchWidth, ScratchHeight, Step,
  SampleX, SampleY, Width, Height: Integer; const Bounds: TFireVector; var Pixels: TFirePixels);
var
  X, Y, Left, Top, Right, Bottom, X0, X1, Y0, Y1: Integer;
  U, V, TX, TY, A, B, C, D, Alpha: Single;
  P0, P1, P2, P3: PPIXEL_RGBA;
  Pixel: PPIXEL_RGBA;
begin
  Left := Max(0, Floor(Bounds.X)-Step);
  Top := Max(0, Floor(Bounds.Y)-Step);
  Right := Min(Width-1, Ceil(Bounds.Z)+Step);
  Bottom := Min(Height-1, Ceil(Bounds.W)+Step);
  for Y := Top to Bottom do
  begin
    V := EnsureRange((Y+SampleY+0.5)/Step-0.5, 0.0, ScratchHeight-1.0);
    Y0 := Trunc(V);
    Y1 := Min(Y0+1, ScratchHeight-1);
    TY := V-Y0;
    Pixel := @Pixels[Y*Width+Left];
    for X := Left to Right do
    begin
      U := EnsureRange((X+SampleX+0.5)/Step-0.5, 0.0, ScratchWidth-1.0);
      X0 := Trunc(U);
      X1 := Min(X0+1, ScratchWidth-1);
      TX := U-X0;
      P0 := @Scratch[Y0*ScratchWidth+X0];
      P1 := @Scratch[Y0*ScratchWidth+X1];
      P2 := @Scratch[Y1*ScratchWidth+X0];
      P3 := @Scratch[Y1*ScratchWidth+X1];
      A := (1-TX)*(1-TY)*P0^.A;
      B := TX*(1-TY)*P1^.A;
      C := (1-TX)*TY*P2^.A;
      D := TX*TY*P3^.A;
      Alpha := A+B+C+D;
      if Alpha >= 0.5 then
      begin
        Pixel^.R := Round((A*P0^.R+B*P1^.R+C*P2^.R+D*P3^.R)/Alpha);
        Pixel^.G := Round((A*P0^.G+B*P1^.G+C*P2^.G+D*P3^.G)/Alpha);
        Pixel^.B := Round((A*P0^.B+B*P1^.B+C*P2^.B+D*P3^.B)/Alpha);
        Pixel^.A := Round(Alpha);
      end;
      Inc(Pixel);
    end;
  end;
end;

procedure RasterFire(const Scene: TFireScene; const Area: TRect;
  var Pixels, Scratch: TFirePixels);
const
  SAMPLE_BUDGET = 800000;
var
  I, Count, Step, FirstSpark, Width, Height, SampleX, SampleY, ScratchWidth, ScratchHeight: Integer;
  Work: Double;
  Bounds: TFireVector;
begin
  Width := Area.Width;
  Height := Area.Height;
  SetLength(Pixels, Width*Height);
  FillChar(Pixels[0], Length(Pixels)*SizeOf(TPIXEL_RGBA), 0);
  Count := Trunc(Scene.Info.X);
  if Count = 0 then Exit;
  Work := 0;
  FirstSpark := Count;
  for I := 0 to Count-1 do
  begin
    if Trunc(Scene.Fields[I].Clip.X) = Ord(fkSpark) then
    begin
      FirstSpark := I;
      Break;
    end;
    Bounds := Scene.Fields[I].Bounds;
    Work := Work+Max(0.0, Min(Area.Right, Bounds.Z)-Max(Area.Left, Bounds.X))*
      Max(0.0, Min(Area.Bottom, Bounds.W)-Max(Area.Top, Bounds.Y));
  end;
  // CPUに切り替わった場合、重い炎と煙の評価を減らして火の粉は個別に原寸で描く。
  Step := EnsureRange(Ceil(Sqrt(Work/SAMPLE_BUDGET)), 1, 5);
  if Step = 1 then
    RasterFields(Scene, Width, Height, Area.Left, Area.Top, 1, 0, Count-1, Pixels)
  else
  begin
    // 画像枠が動いても、縮小描画は基準シーンの同じ位置でサンプリングする。
    SampleX := Area.Left-Floor(Area.Left/Step)*Step;
    SampleY := Area.Top-Floor(Area.Top/Step)*Step;
    ScratchWidth := (Width+SampleX+Step-1) div Step;
    ScratchHeight := (Height+SampleY+Step-1) div Step;
    SetLength(Scratch, ScratchWidth*ScratchHeight);
    FillChar(Scratch[0], Length(Scratch)*SizeOf(TPIXEL_RGBA), 0);
    RasterFields(Scene, ScratchWidth, ScratchHeight, Area.Left-SampleX, Area.Top-SampleY,
      Step, 0, FirstSpark-1, Scratch);
    Bounds := Vector(Scene.Bounds.X-Area.Left, Scene.Bounds.Y-Area.Top,
      Scene.Bounds.Z-Area.Left, Scene.Bounds.W-Area.Top);
    ExpandFields(Scratch, ScratchWidth, ScratchHeight, Step, SampleX, SampleY,
      Width, Height, Bounds, Pixels);
    RasterFields(Scene, Width, Height, Area.Left, Area.Top, 1, FirstSpark, Count-1, Pixels);
  end;
end;

end.
