CREATE OR ALTER VIEW dbo.OFFSHORE_VENDOR_SAMPLE_WORK AS
SELECT
    CAST('SAMPLE' AS VARCHAR(20)) AS kind,
    sr.id,
    sr.id                         AS sampleRequestId,
    CAST(NULL AS INT)             AS preProductionRequestId,
    sr.designId, sr.vendor, sr.photo, sr.physical, sr.quantity,
    sr.requiredBy, sr.eta, sr.etd, sr.trackingNo,
    sr.createdAt, sr.createdBy, sr.approvedAt, sr.cancelledAt,
    sr.designOrdersId,
    ISNULL(sr.byPassed, 0)        AS byPassed
FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sr
UNION ALL
SELECT
    'PRE_PRODUCTION',
    pp.id,
    NULL,
    pp.id,
    pp.designId, pp.vendor, pp.photo, pp.physical, pp.quantity,
    pp.requiredBy, pp.eta, pp.etd, pp.trackingNo,
    pp.createdAt, pp.createdBy, pp.approvedAt, pp.cancelledAt,
    NULL,
    CAST(0 AS BIT)
FROM dbo.OFFSHORE_PRE_PRODUCTION_REQUEST pp;





