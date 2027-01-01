{
  den.aspects.journald.nixos.services.journald.settings.Journal = {
    SystemMaxUse = "500M";
    SystemKeepFree = "1G";
    SystemMaxFileSize = "100M";
    MaxRetentionSec = "7day";
  };
}
