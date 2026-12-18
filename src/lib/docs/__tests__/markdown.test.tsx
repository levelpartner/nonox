import { describe, expect, it } from 'vitest'
import { createElement } from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
import { DocsMarkdown } from '../markdown'

const render = (source: string) => renderToStaticMarkup(createElement(DocsMarkdown, { source }))

describe('DocsMarkdown h3 anchors', () => {
  it('gives an error-code heading the lowercase anchor docs_url points at', () => {
    expect(render('### PERIOD_LOCKED')).toContain('id="period_locked"')
  })

  it('leaves an ordinary heading without an id', () => {
    expect(render('### Getting started')).not.toContain('id=')
  })
})
