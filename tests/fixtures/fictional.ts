/**
 * Every fictional organisation number used in tests, examples and docs.
 *
 * Real-looking numbers anywhere else fail private/scripts/third-party-scan.mjs
 * (nonox-cloud only). Each number below passes the Luhn check and sits past
 * the ranges Bolagsverket has allocated so far (aktiebolag 559990-, other
 * groups x99990-), so no company holds it. Add a new number here before you
 * use it; never use a real company number as test data.
 */
export const FICTIONAL_ORG_NUMBERS = [
  '202199-0011',
  '202199-0029',
  '202199-0037',
  '202199-0045',
  '559990-0015',
  '559990-0023',
  '559990-0031',
  '559990-0049',
  '559990-0056',
  '559990-0064',
  '559990-0072',
  '559990-0080',
  '559990-0098',
  '559990-0106',
  '559990-0114',
  '559990-0122',
  '559990-0130',
  '559990-0148',
  '559990-0155',
  '559990-0163',
  '559990-0171',
  '559990-0189',
  '559990-0197',
  '559990-0205',
  '559990-0213',
  '559990-0221',
  '559990-0239',
  '559990-0247',
  '559990-0254',
  '559990-0262',
  '559990-0270',
  '559990-0288',
  '559990-0296',
  '559990-0304',
  '559990-0312',
  '559990-0320',
  '559990-0338',
  '559990-0346',
  '559990-0353',
  '559990-0361',
  '559990-0379',
  '559990-0387',
  '559990-0395',
  '559990-0403',
  '559990-0411',
  '559990-0429',
  '559990-0437',
  '559990-0445',
  '559990-0452',
  '559990-0460',
  '559990-0478',
  '559990-0486',
  '559990-0494',
  '559990-0502',
  '559990-0510',
  '559990-0528',
  '559990-0536',
  '559990-0544',
  '559990-0551',
  '769990-0010',
  '769990-0028',
  '809990-0014',
  '809990-0022',
  '809990-0030',
  '809990-0048',
  '809990-0055',
  '969990-0016',
  '969990-0024',
  '969990-0032',
  '969990-0040',
  '969990-0057',
  '969990-0065',
] as const

/** Obviously fake placeholders some tests use on purpose (repeated digits). */
export const PLACEHOLDER_ORG_NUMBERS = ['222222-2222', '555555-5555', '999999-9999'] as const

/** The fictional aktiebolag most tests use. */
export const FICTIONAL_AB = '559990-0353'
