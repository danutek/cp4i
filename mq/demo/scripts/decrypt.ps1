param (
    [Parameter(Mandatory=$true)]
    [string]$InputFile,

    [Parameter(Mandatory=$true)]
    [string]$OutputFile,

    [int]$Iterations = 100000
)

# Prompt securely for the password
$SecurePass = Read-Host "Enter decryption password" -AsSecureString
$BSTR = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecurePass)
$PasswordBytes = [System.Text.Encoding]::UTF8.GetBytes([System.Runtime.InteropServices.Marshal]::PtrToStringAuto($BSTR))
[System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($BSTR)

# Read the encrypted file bytes
$FileBytes = [System.IO.File]::ReadAllBytes((Resolve-Path $InputFile))

# Verify OpenSSL "Salted__" header (first 8 bytes)
$Header = [System.Text.Encoding]::ASCII.GetString($FileBytes[0..7])
if ($Header -ne "Salted__") {
    throw "Invalid file format: Missing OpenSSL 'Salted__' header."
}

# Extract the 8-byte salt (bytes 8..15) and ciphertext (bytes 16..end)
$Salt = $FileBytes[8..15]
$CipherText = $FileBytes[16..($FileBytes.Length - 1)]

# Derive the 32-byte Key and 16-byte IV using PBKDF2-HMAC-SHA256
$DeriveBytes = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
    $PasswordBytes, 
    $Salt, 
    $Iterations, 
    [System.Security.Cryptography.HashAlgorithmName]::SHA256
)
$Key = $DeriveBytes.GetBytes(32) # 256-bit key
$IV  = $DeriveBytes.GetBytes(16) # 128-bit IV

# Configure AES-256-CBC decryption
$Aes = [System.Security.Cryptography.Aes]::Create()
$Aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
$Aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
$Aes.Key = $Key
$Aes.IV = $IV

# Decrypt and write to output file
try {
    $Decryptor = $Aes.CreateDecryptor()
    $PlainBytes = $Decryptor.TransformFinalBlock($CipherText, 0, $CipherText.Length)
    [System.IO.File]::WriteAllBytes($OutputFile, $PlainBytes)
    Write-Host "Successfully decrypted to $OutputFile" -ForegroundColor Green
}
catch {
    Write-Error "Decryption failed. Verify your password and iteration count."
}
finally {
    $Aes.Dispose()
    $DeriveBytes.Dispose()
}
