param([string[]]$Send, [string]$Dump)

function Send-Mon($cmds) {
  $c = New-Object System.Net.Sockets.TcpClient('127.0.0.1',55555)
  $s = $c.GetStream(); $w = New-Object System.IO.StreamWriter($s); $w.AutoFlush=$true
  Start-Sleep -Milliseconds 300
  foreach ($cmd in $cmds) { $w.WriteLine($cmd); Start-Sleep -Milliseconds 250 }
  Start-Sleep -Milliseconds 300; $c.Close()
}

function Convert-PpmPng($ppm,$png){
  Add-Type -AssemblyName System.Drawing
  $bytes=[System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $ppm).Path)
  $i=0;$fields=@();$sb=''
  while($fields.Count -lt 4){$ch=[char]$bytes[$i];$i++; if($ch -match '\s'){if($sb -ne ''){$fields+=$sb;$sb=''}}else{$sb+=$ch}}
  $w=[int]$fields[1];$h=[int]$fields[2]
  $bmp=New-Object System.Drawing.Bitmap($w,$h,[System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
  $rect=New-Object System.Drawing.Rectangle(0,0,$w,$h)
  $data=$bmp.LockBits($rect,[System.Drawing.Imaging.ImageLockMode]::WriteOnly,[System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
  $stride=$data.Stride;$scan=$data.Scan0;$row=New-Object byte[] $stride
  for($y=0;$y -lt $h;$y++){for($x=0;$x -lt $w;$x++){$src=$i+($y*$w+$x)*3;$row[$x*3]=$bytes[$src+2];$row[$x*3+1]=$bytes[$src+1];$row[$x*3+2]=$bytes[$src]};[System.Runtime.InteropServices.Marshal]::Copy($row,0,([IntPtr]($scan.ToInt64()+$y*$stride)),$stride)}
  $bmp.UnlockBits($data);$bmp.Save((Resolve-Path -LiteralPath '.').Path+"\$png",[System.Drawing.Imaging.ImageFormat]::Png);$bmp.Dispose()
}

if ($Send) { Send-Mon $Send }
if ($Dump) {
  $full=(Resolve-Path -LiteralPath '.').Path+"\$Dump.ppm"
  Send-Mon @("screendump $full"); Start-Sleep -Milliseconds 800
  Convert-PpmPng "$Dump.ppm" "$Dump.png"; "wrote $Dump.png"
}
