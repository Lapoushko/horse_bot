$ErrorActionPreference='Stop'
$w=Join-Path $env:TEMP ("wake-"+[guid]::NewGuid())
New-Item -ItemType Directory -Path $w | Out-Null
$src=Join-Path $PSScriptRoot 'wake_test.cpp'
Add-Type -AssemblyName System.Speech
$s=New-Object System.Speech.Synthesis.SpeechSynthesizer
$fmt=New-Object System.Speech.AudioFormat.SpeechAudioFormatInfo(16000,[System.Speech.AudioFormat.AudioBitsPerSample]::Sixteen,[System.Speech.AudioFormat.AudioChannel]::Mono)
$i=0
foreach($word in @('Карамелька','Карамелька','Карамелька','Карамелька','Карамелька','Карусель','Карамель','Расскажи сказку','Привет','Погода','Солнышко','Открой сайт','Мармеладка','Карандаш','Музыка')){
$s.SelectVoice($(if(($i -eq 4 -or $i -eq 1)){'Microsoft Pavel'}else{'Microsoft Irina Desktop'}))
$s.Rate=$(if(($i -lt 3 -and $i -ne 1)){$i-1}elseif($i -eq 1){-1}elseif($i -eq 3){2}else{0})
$s.SetOutputToWaveFile("$w/wake$i.wav",$fmt)
$s.Speak($word)
$s.SetOutputToNull()
$i++;
}
$s.Dispose()
Push-Location $w
try {
  cl.exe /nologo /std:c++17 /EHsc $src
  if($LASTEXITCODE){throw 'compile'}
  & ./wake_test.exe --speech
  if($LASTEXITCODE){throw 'speech'}
} finally { Pop-Location }